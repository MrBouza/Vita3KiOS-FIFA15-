// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License along
// with this program; if not, write to the Free Software Foundation, Inc.,
// 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

#pragma once

#include <vkutil/objects.h>

#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>

namespace renderer::vulkan {

struct VKState;
struct Viewport;

// Frame generation: for a game running at about 30 FPS, an in-between frame is made from the two
// latest frames and shown halfway between them, so the screen moves at 60. Games give no motion
// vectors, so motion is estimated from the pictures themselves (block matching on a small brightness
// copy, coarse then fine), then each pixel is moved halfway along it. Where the estimate isn't trusted
// the newer frame is shown as it is, so the worst case is the frame the player would have seen anyway.
// The real frame is shown half a frame later than without it (about 16 ms at 30 FPS).

// Turned on for the game being played (Swift sets it at launch and from the game menu)
std::atomic<bool> &frame_generation_enabled();
// Continuous: an in-between frame for every game frame, whatever the game's pace and the phone's heat
std::atomic<bool> &frame_generation_continuous();
bool continuous_frame_generation_enabled();
// In-between frames shown so far (for the performance overlay)
std::atomic<uint64_t> &frame_generation_count();

class FrameGenerator {
public:
    explicit FrameGenerator(VKState &state);
    ~FrameGenerator();

    FrameGenerator(const FrameGenerator &) = delete;
    FrameGenerator &operator=(const FrameGenerator &) = delete;

    // false if the shaders couldn't be loaded (then it is never used)
    bool ready() const { return ok; }

    // Notes a new game frame and returns how many interpolated frames fit the cadence.
    unsigned new_frame(std::chrono::steady_clock::time_point now, unsigned refresh_hz);
    // Keeps the latest frame and returns up to two generated image views in presentation order.
    std::array<vk::ImageView, 2> record(vk::CommandBuffer cmd, vk::ImageView src, vk::ImageLayout src_layout, const Viewport &viewport, unsigned generated_count);
    // Its size (for the screen filter)
    uint32_t width() const { return hist_w; }
    uint32_t height() const { return hist_h; }

    // The resources were used by the commands submitted just before this call: this fence (signalled
    // by an empty submit right after) tells when they can be written again
    vk::Fence fence() const { return done; }
    void fence_submitted() { fence_pending = true; }
    bool touched = false;

    // Delay between presents in the group, bounded by the panel refresh period.
    std::chrono::nanoseconds presentation_interval(unsigned frame_count, unsigned refresh_hz) const;
    // Forget the history (a pause, a size change): the next frames start over
    void reset() {
        history_valid = false;
        last_frame = {};
        interval_ms = 0.0;
        active = false;
        in_range_run = 0;
        out_of_range_run = 0;
        phases = 1;
        static_pairs = 0;
        diff_pending = false;
    }

private:
    VKState &state;
    bool ok = false;

    vk::Sampler sampler;
    vk::DescriptorSetLayout set_layout;
    vk::PipelineLayout pipeline_layout;
    vk::DescriptorPool pool;
    // prepare, luma (2 levels), motion (2 levels), smooth, synth
    std::array<vk::DescriptorSet, 8> sets{};
    vk::Pipeline prepare_pipeline, luma_pipeline, motion_pipeline, smooth_pipeline, synth_pipeline;
    std::array<vk::ShaderModule, 5> modules{};

    std::array<vkutil::Image, 2> hist;
    std::array<vkutil::Image, 2> luma1;
    std::array<vkutil::Image, 2> luma0;
    vkutil::Image field0, field1, field2;
    std::array<vkutil::Image, 2> intermediate;
    uint32_t hist_w = 0, hist_h = 0;
    uint32_t l1_w = 0, l1_h = 0, l0_w = 0, l0_h = 0;
    int newest = 0;
    bool history_valid = false;
    bool images_fresh = false;

    vk::Fence done;
    bool fence_pending = false;

    // Still pictures (see fg_diff.comp): the changed texels of the last pair, read back once the fence
    // says the GPU is done with it. Optional: without the shader, every pair is treated as moving.
    vk::DescriptorSetLayout diff_set_layout;
    vk::PipelineLayout diff_pipeline_layout;
    vk::DescriptorPool diff_pool;
    vk::DescriptorSet diff_set;
    vk::Pipeline diff_pipeline;
    vk::ShaderModule diff_module;
    vkutil::Buffer diff_buffer;
    bool diff_ok = false;
    bool diff_pending = false;
    // game frame pairs in a row with nothing changed
    int static_pairs = 0;
    void init_still_detection();

    std::chrono::steady_clock::time_point last_frame{};
    double interval_ms = 0.0; // smoothed
    bool repeat_current = false;
    unsigned phases = 1;
    // Whether in-between frames are being made (with hysteresis, see new_frame)
    bool active = false;
    int in_range_run = 0;
    int out_of_range_run = 0;

    void create_images(uint32_t w, uint32_t h);
    void destroy_images();
    void write_set(vk::DescriptorSet set, std::array<vk::ImageView, 3> sampled, vk::ImageView storage, vk::ImageLayout first_layout = vk::ImageLayout::eGeneral);
    void dispatch(vk::CommandBuffer cmd, vk::Pipeline pipeline, vk::DescriptorSet set, uint32_t w, uint32_t h, const void *params);
};

} // namespace renderer::vulkan
