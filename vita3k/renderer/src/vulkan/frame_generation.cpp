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

#include "renderer/vulkan/frame_generation.h"

#include "renderer/vulkan/state.h"
#include "util/log.h"
#include "vkutil/vkutil.h"

#include <algorithm>
#include <cmath>

namespace renderer::vulkan {

std::atomic<bool> &frame_generation_enabled() {
    static std::atomic<bool> enabled{ false };
    return enabled;
}

std::atomic<bool> &frame_generation_continuous() {
    static std::atomic<bool> continuous{ false };
    return continuous;
}

bool continuous_frame_generation_enabled() {
    return frame_generation_enabled().load(std::memory_order_relaxed)
        && frame_generation_continuous().load(std::memory_order_relaxed);
}

std::atomic<uint64_t> &frame_generation_count() {
    static std::atomic<uint64_t> count{ 0 };
    return count;
}

namespace {

// Matches the push constant block of the fg_*.comp shaders
struct Params {
    int32_t src_offset[2];
    int32_t src_size[2];
    int32_t tex_size[2];
    int32_t dst_size[2];
    float p[4];
};
static_assert(sizeof(Params) == 48);

constexpr uint32_t group = 8;
// width of the brightness copy the motion is searched in (a quarter of the Vita's screen)
constexpr uint32_t analysis_width = 240;
// motion search: +-8 texels on the coarse level (+-64 Vita pixels), refined by +-2 on the finer one
constexpr float coarse_radius = 8.0f;
constexpr float fine_radius = 2.0f;
// cost of motion per texel of vector length, so flat areas don't wander
constexpr float motion_cost = 0.002f;
// a match whose mean brightness difference is above the first is trusted less, above the second not at all
constexpr float trust_from = 0.04f;
constexpr float trust_until = 0.12f;
// game frame times frame generation is for: about 45 down to about 15 FPS
constexpr double min_interval_ms = 22.0;
constexpr double max_interval_ms = 66.0;
// It turns on after this many game frames in that range in a row, and off only after this many out
// of it: a single quick or slow frame no longer switches it (that showed as smooth / not smooth / smooth)
constexpr int frames_to_start = 4;
constexpr int frames_to_stop = 20;

uint32_t blocks(uint32_t size) {
    return std::max(1u, (size + 3) / 4);
}

} // namespace

FrameGenerator::FrameGenerator(VKState &state)
    : state(state) {
    vk::Device device = state.device;

    const fs::path dir = state.static_assets / "shaders-builtin/vulkan";
    const char *names[] = { "fg_prepare.comp.spv", "fg_luma.comp.spv", "fg_motion.comp.spv", "fg_smooth.comp.spv", "fg_synth.comp.spv" };
    for (size_t i = 0; i < modules.size(); i++) {
        modules[i] = vkutil::load_shader(device, dir / names[i]);
        if (!modules[i]) {
            LOG_ERROR("Frame generation: {} is missing, frame generation stays off", names[i]);
            return;
        }
    }

    sampler = device.createSampler(vk::SamplerCreateInfo{
        .magFilter = vk::Filter::eLinear,
        .minFilter = vk::Filter::eLinear,
        .addressModeU = vk::SamplerAddressMode::eClampToEdge,
        .addressModeV = vk::SamplerAddressMode::eClampToEdge,
        .addressModeW = vk::SamplerAddressMode::eClampToEdge,
    });

    std::array<vk::DescriptorSetLayoutBinding, 4> bindings{};
    for (uint32_t i = 0; i < 3; i++) {
        bindings[i] = vk::DescriptorSetLayoutBinding{
            .binding = i,
            .descriptorType = vk::DescriptorType::eCombinedImageSampler,
            .descriptorCount = 1,
            .stageFlags = vk::ShaderStageFlagBits::eCompute,
            .pImmutableSamplers = &sampler,
        };
    }
    bindings[3] = vk::DescriptorSetLayoutBinding{
        .binding = 3,
        .descriptorType = vk::DescriptorType::eStorageImage,
        .descriptorCount = 1,
        .stageFlags = vk::ShaderStageFlagBits::eCompute,
    };
    vk::DescriptorSetLayoutCreateInfo layout_info{};
    layout_info.setBindings(bindings);
    set_layout = device.createDescriptorSetLayout(layout_info);

    const vk::PushConstantRange push{
        .stageFlags = vk::ShaderStageFlagBits::eCompute,
        .offset = 0,
        .size = sizeof(Params),
    };
    vk::PipelineLayoutCreateInfo pipeline_layout_info{};
    pipeline_layout_info.setSetLayouts(set_layout);
    pipeline_layout_info.setPushConstantRanges(push);
    pipeline_layout = device.createPipelineLayout(pipeline_layout_info);

    const std::array<vk::DescriptorPoolSize, 2> pool_sizes{
        vk::DescriptorPoolSize{ .type = vk::DescriptorType::eCombinedImageSampler, .descriptorCount = static_cast<uint32_t>(sets.size() * 3) },
        vk::DescriptorPoolSize{ .type = vk::DescriptorType::eStorageImage, .descriptorCount = static_cast<uint32_t>(sets.size()) },
    };
    vk::DescriptorPoolCreateInfo pool_info{ .maxSets = static_cast<uint32_t>(sets.size()) };
    pool_info.setPoolSizes(pool_sizes);
    pool = device.createDescriptorPool(pool_info);

    std::array<vk::DescriptorSetLayout, 8> layouts;
    layouts.fill(set_layout);
    vk::DescriptorSetAllocateInfo alloc_info{ .descriptorPool = pool };
    alloc_info.setSetLayouts(layouts);
    const auto allocated = device.allocateDescriptorSets(alloc_info);
    std::copy(allocated.begin(), allocated.end(), sets.begin());

    vk::Pipeline *pipelines[] = { &prepare_pipeline, &luma_pipeline, &motion_pipeline, &smooth_pipeline, &synth_pipeline };
    for (size_t i = 0; i < modules.size(); i++) {
        const vk::ComputePipelineCreateInfo info{
            .stage = {
                .stage = vk::ShaderStageFlagBits::eCompute,
                .module = modules[i],
                .pName = "main" },
            .layout = pipeline_layout,
        };
        const auto result = device.createComputePipeline(nullptr, info);
        if (result.result != vk::Result::eSuccess) {
            LOG_ERROR("Frame generation: pipeline {} failed ({}), frame generation stays off", names[i], vk::to_string(result.result));
            return;
        }
        *pipelines[i] = result.value;
    }

    done = device.createFence(vk::FenceCreateInfo{});
    ok = true;
    init_still_detection();
    LOG_INFO("Frame generation ready{}", diff_ok ? "" : " (without still-picture detection)");
}

void FrameGenerator::init_still_detection() {
    vk::Device device = state.device;
    diff_module = vkutil::load_shader(device, state.static_assets / "shaders-builtin/vulkan/fg_diff.comp.spv");
    if (!diff_module)
        return;

    std::array<vk::DescriptorSetLayoutBinding, 3> bindings{};
    for (uint32_t i = 0; i < 2; i++) {
        bindings[i] = vk::DescriptorSetLayoutBinding{
            .binding = i,
            .descriptorType = vk::DescriptorType::eCombinedImageSampler,
            .descriptorCount = 1,
            .stageFlags = vk::ShaderStageFlagBits::eCompute,
            .pImmutableSamplers = &sampler,
        };
    }
    bindings[2] = vk::DescriptorSetLayoutBinding{
        .binding = 2,
        .descriptorType = vk::DescriptorType::eStorageBuffer,
        .descriptorCount = 1,
        .stageFlags = vk::ShaderStageFlagBits::eCompute,
    };
    vk::DescriptorSetLayoutCreateInfo layout_info{};
    layout_info.setBindings(bindings);
    diff_set_layout = device.createDescriptorSetLayout(layout_info);

    const vk::PushConstantRange push{
        .stageFlags = vk::ShaderStageFlagBits::eCompute,
        .offset = 0,
        .size = sizeof(Params),
    };
    vk::PipelineLayoutCreateInfo pipeline_layout_info{};
    pipeline_layout_info.setSetLayouts(diff_set_layout);
    pipeline_layout_info.setPushConstantRanges(push);
    diff_pipeline_layout = device.createPipelineLayout(pipeline_layout_info);

    const std::array<vk::DescriptorPoolSize, 2> pool_sizes{
        vk::DescriptorPoolSize{ .type = vk::DescriptorType::eCombinedImageSampler, .descriptorCount = 2 },
        vk::DescriptorPoolSize{ .type = vk::DescriptorType::eStorageBuffer, .descriptorCount = 1 },
    };
    vk::DescriptorPoolCreateInfo pool_info{ .maxSets = 1 };
    pool_info.setPoolSizes(pool_sizes);
    diff_pool = device.createDescriptorPool(pool_info);
    vk::DescriptorSetAllocateInfo alloc_info{ .descriptorPool = diff_pool };
    alloc_info.setSetLayouts(diff_set_layout);
    diff_set = device.allocateDescriptorSets(alloc_info)[0];

    const vk::ComputePipelineCreateInfo info{
        .stage = {
            .stage = vk::ShaderStageFlagBits::eCompute,
            .module = diff_module,
            .pName = "main" },
        .layout = diff_pipeline_layout,
    };
    const auto result = device.createComputePipeline(nullptr, info);
    if (result.result != vk::Result::eSuccess) {
        LOG_WARN("Frame generation: still-picture detection unavailable ({})", vk::to_string(result.result));
        return;
    }
    diff_pipeline = result.value;

    // Read by the CPU after the frame's fence: host visible and coherent (all memory is, on Apple GPUs)
    static constexpr vma::AllocationCreateInfo readback_alloc = {
        .flags = vma::AllocationCreateFlagBits::eHostAccessRandom | vma::AllocationCreateFlagBits::eMapped,
        .usage = vma::MemoryUsage::eAuto,
        .requiredFlags = vk::MemoryPropertyFlagBits::eHostVisible | vk::MemoryPropertyFlagBits::eHostCoherent,
    };
    diff_buffer = vkutil::Buffer(sizeof(uint32_t) * 4);
    diff_buffer.init_buffer(vk::BufferUsageFlagBits::eStorageBuffer | vk::BufferUsageFlagBits::eTransferDst, readback_alloc);
    diff_ok = diff_buffer.buffer && diff_buffer.mapped_data;
}

FrameGenerator::~FrameGenerator() {
    vk::Device device = state.device;
    if (fence_pending)
        (void)device.waitForFences(done, VK_TRUE, 1'000'000'000ULL);
    destroy_images();
    for (vk::Pipeline p : { prepare_pipeline, luma_pipeline, motion_pipeline, smooth_pipeline, synth_pipeline })
        if (p)
            device.destroy(p);
    for (vk::ShaderModule m : modules)
        if (m)
            device.destroy(m);
    if (pool)
        device.destroy(pool);
    if (pipeline_layout)
        device.destroy(pipeline_layout);
    if (set_layout)
        device.destroy(set_layout);
    if (sampler)
        device.destroy(sampler);
    if (done)
        device.destroy(done);
    diff_buffer.destroy();
    if (diff_pipeline)
        device.destroy(diff_pipeline);
    if (diff_module)
        device.destroy(diff_module);
    if (diff_pool)
        device.destroy(diff_pool);
    if (diff_pipeline_layout)
        device.destroy(diff_pipeline_layout);
    if (diff_set_layout)
        device.destroy(diff_set_layout);
}

void FrameGenerator::destroy_images() {
    for (auto *list : { &hist, &luma1, &luma0 })
        for (auto &img : *list)
            img.destroy();
    field0.destroy();
    field1.destroy();
    field2.destroy();
    for (auto &image : intermediate)
        image.destroy();
    hist_w = hist_h = 0;
}

void FrameGenerator::create_images(uint32_t w, uint32_t h) {
    hist_w = w;
    hist_h = h;
    l1_w = std::min(w, analysis_width);
    l1_h = std::max(1u, static_cast<uint32_t>(std::lround(static_cast<double>(l1_w) * h / w)));
    l0_w = std::max(1u, (l1_w + 1) / 2);
    l0_h = std::max(1u, (l1_h + 1) / 2);

    const auto make = [](vkutil::Image &img, uint32_t iw, uint32_t ih, vk::Format format) {
        img = vkutil::Image(iw, ih, format);
        img.init_image(vk::ImageUsageFlagBits::eStorage | vk::ImageUsageFlagBits::eSampled);
    };
    for (auto &img : hist)
        make(img, w, h, vk::Format::eR8G8B8A8Unorm);
    for (auto &img : luma1)
        make(img, l1_w, l1_h, vk::Format::eR16Sfloat);
    for (auto &img : luma0)
        make(img, l0_w, l0_h, vk::Format::eR16Sfloat);
    make(field0, blocks(l0_w), blocks(l0_h), vk::Format::eR16G16B16A16Sfloat);
    make(field1, blocks(l1_w), blocks(l1_h), vk::Format::eR16G16B16A16Sfloat);
    make(field2, blocks(l1_w), blocks(l1_h), vk::Format::eR16G16B16A16Sfloat);
    make(intermediate[0], w, h, vk::Format::eR8G8B8A8Unorm);
    images_fresh = true;
    LOG_INFO("Frame generation: {}x{} frames, motion searched at {}x{}", w, h, l1_w, l1_h);
}

void FrameGenerator::write_set(vk::DescriptorSet set, std::array<vk::ImageView, 3> sampled, vk::ImageView storage, vk::ImageLayout first_layout) {
    std::array<vk::DescriptorImageInfo, 4> infos{};
    std::array<vk::WriteDescriptorSet, 4> writes{};
    for (uint32_t i = 0; i < 3; i++) {
        // a binding the pass doesn't read still needs a valid picture
        infos[i] = vk::DescriptorImageInfo{
            .imageView = sampled[i] ? sampled[i] : luma0[0].view,
            .imageLayout = (i == 0 && sampled[i]) ? first_layout : vk::ImageLayout::eGeneral,
        };
        writes[i] = vk::WriteDescriptorSet{
            .dstSet = set,
            .dstBinding = i,
            .descriptorCount = 1,
            .descriptorType = vk::DescriptorType::eCombinedImageSampler,
            .pImageInfo = &infos[i],
        };
    }
    infos[3] = vk::DescriptorImageInfo{ .imageView = storage, .imageLayout = vk::ImageLayout::eGeneral };
    writes[3] = vk::WriteDescriptorSet{
        .dstSet = set,
        .dstBinding = 3,
        .descriptorCount = 1,
        .descriptorType = vk::DescriptorType::eStorageImage,
        .pImageInfo = &infos[3],
    };
    state.device.updateDescriptorSets(writes, {});
}

void FrameGenerator::dispatch(vk::CommandBuffer cmd, vk::Pipeline pipeline, vk::DescriptorSet set, uint32_t w, uint32_t h, const void *params) {
    cmd.bindPipeline(vk::PipelineBindPoint::eCompute, pipeline);
    cmd.bindDescriptorSets(vk::PipelineBindPoint::eCompute, pipeline_layout, 0, set, {});
    cmd.pushConstants(pipeline_layout, vk::ShaderStageFlagBits::eCompute, 0, sizeof(Params), params);
    cmd.dispatch((w + group - 1) / group, (h + group - 1) / group, 1);
    // the next pass reads what this one wrote
    const vk::MemoryBarrier barrier{
        .srcAccessMask = vk::AccessFlagBits::eShaderWrite,
        .dstAccessMask = vk::AccessFlagBits::eShaderRead | vk::AccessFlagBits::eShaderWrite,
    };
    cmd.pipelineBarrier(vk::PipelineStageFlagBits::eComputeShader,
        vk::PipelineStageFlagBits::eComputeShader | vk::PipelineStageFlagBits::eFragmentShader | vk::PipelineStageFlagBits::eTransfer,
        vk::DependencyFlags(), barrier, {}, {});
}

unsigned FrameGenerator::new_frame(std::chrono::steady_clock::time_point now, unsigned refresh_hz) {
    const bool first = last_frame == std::chrono::steady_clock::time_point{};
    const double dt = first ? 0.0 : std::chrono::duration<double, std::milli>(now - last_frame).count();
    last_frame = now;
    const bool discontinuity = first || dt <= 0.0 || dt > 250.0;
    repeat_current = false;
    if (discontinuity) {
        history_valid = false;
        in_range_run = 0;
        out_of_range_run = 0;
        active = false;
        if (!continuous_frame_generation_enabled()) {
            interval_ms = 0.0;
            return 0;
        }
        // The old frame is too far away to interpolate. Keep the pair's cadence by
        // repeating the new frame. Keep the established multiplier across a loading screen,
        // but leave the panel to games which were already using every refresh.
        const bool starting = interval_ms <= 0.0;
        if (starting)
            interval_ms = 1000.0 / 30.0;
        repeat_current = true;
        if (interval_ms < 1800.0 / refresh_hz)
            return 0;
        return starting || refresh_hz < 100 ? 1 : phases;
    }
    // One hitch or burst does not change the presentation interval abruptly.
    const double sample = interval_ms == 0.0 ? dt : std::clamp(dt, interval_ms * 0.5, interval_ms * 2.0);
    interval_ms = interval_ms == 0.0 ? dt : interval_ms * 0.9 + sample * 0.1;

    // A panel has one slot per refresh. Keep enough headroom to avoid throttling
    // native 60 FPS titles on a 60 Hz panel. Hysteresis keeps the multiplier stable.
    const double refresh_ms = 1000.0 / refresh_hz;
    if (refresh_hz < 100 || interval_ms < 2.75 * refresh_ms)
        phases = 1;
    else if (interval_ms >= 3.1 * refresh_ms)
        phases = 2;
    const bool has_spare_refresh = interval_ms >= 1.8 * refresh_ms;
    if (continuous_frame_generation_enabled())
        return has_spare_refresh ? phases : 0;

    const bool pace_in_range = interval_ms >= (refresh_hz >= 100 ? 14.0 : min_interval_ms) && interval_ms <= max_interval_ms;
    if (pace_in_range) {
        out_of_range_run = 0;
        if (!active && ++in_range_run >= frames_to_start)
            active = true;
    } else {
        in_range_run = 0;
        if (active && ++out_of_range_run >= frames_to_stop)
            active = false;
    }
    if (!active)
        return 0;
    // Once on, every frame gets its in-between frame, hitches included (the motion search falls back
    // to the newer frame where it isn't sure). Games hand frames over unevenly (two close together,
    // then a gap: Gravity Rush at 30 made only 5 to 20 a second when close pairs were skipped), so only
    // a frame right on top of the last one is skipped.
    return has_spare_refresh && dt >= interval_ms * 0.2 ? phases : 0;
}

std::chrono::nanoseconds FrameGenerator::presentation_interval(unsigned frame_count, unsigned refresh_hz) const {
    const double spacing = std::clamp(interval_ms / frame_count - 0.8, 920.0 / refresh_hz, max_interval_ms / 2.0);
    return std::chrono::nanoseconds(static_cast<int64_t>(spacing * 1'000'000.0));
}

std::array<vk::ImageView, 2> FrameGenerator::record(vk::CommandBuffer cmd, vk::ImageView src, vk::ImageLayout src_layout, const Viewport &viewport, unsigned generated_count) {
    if (!ok || !src || viewport.width == 0 || viewport.height == 0 || viewport.texture_width == 0 || viewport.texture_height == 0)
        return {};

    if (!generated_count && continuous_frame_generation_enabled()) {
        // Native frames already fill the panel. Leave its GPU budget to the game.
        history_valid = false;
        return {};
    }

    // the images were last used by commands that may still run
    if (fence_pending) {
#if defined(VITA3K_PLATFORM_IOS)
        // The real frame still fits the current refresh when interpolation has run over budget.
        constexpr uint64_t fence_budget_ns = 2'000'000;
#else
        constexpr uint64_t fence_budget_ns = 1'000'000'000;
#endif
        if (state.device.waitForFences(done, VK_TRUE, fence_budget_ns) != vk::Result::eSuccess) {
            history_valid = false;
            LOG_WARN_ONCE("Frame generation: the previous frame's work did not finish, skipping");
            return {};
        }
        state.device.resetFences(done);
        fence_pending = false;
    }
    if (diff_pending) {
        // the last pair's count: the fence above says the GPU wrote it
        const uint32_t changed = *static_cast<const volatile uint32_t *>(diff_buffer.mapped_data);
        static_pairs = changed == 0 ? std::min(static_pairs + 1, 1000) : 0;
        diff_pending = false;
    }

    if (viewport.width != hist_w || viewport.height != hist_h) {
        destroy_images();
        create_images(viewport.width, viewport.height);
        history_valid = false;
    }
    if (images_fresh) {
        for (auto *list : { &hist, &luma1, &luma0 })
            for (auto &img : *list)
                img.transition_to_discard(cmd, vkutil::ImageLayout::StorageImage);
        for (vkutil::Image *img : { &field0, &field1, &field2, &intermediate[0] })
            img->transition_to_discard(cmd, vkutil::ImageLayout::StorageImage);
        images_fresh = false;
    }
    touched = true;

    const int target = 1 - newest;
    const int32_t w = static_cast<int32_t>(hist_w), h = static_cast<int32_t>(hist_h);

    // keep the frame
    write_set(sets[0], { src, {}, {} }, hist[target].view, src_layout);
    Params params{
        .src_offset = { static_cast<int32_t>(viewport.offset_x), static_cast<int32_t>(viewport.offset_y) },
        .src_size = { w, h },
        .tex_size = { static_cast<int32_t>(viewport.texture_width), static_cast<int32_t>(viewport.texture_height) },
        .dst_size = { w, h },
        .p = { 0, 0, 0, 0 },
    };
    dispatch(cmd, prepare_pipeline, sets[0], hist_w, hist_h, &params);

    // its brightness, at two sizes
    write_set(sets[1], { hist[target].view, {}, {} }, luma1[target].view);
    params = Params{ .dst_size = { static_cast<int32_t>(l1_w), static_cast<int32_t>(l1_h) }, .p = { 0, 0, 0, 0 } };
    dispatch(cmd, luma_pipeline, sets[1], l1_w, l1_h, &params);

    write_set(sets[2], { luma1[target].view, {}, {} }, luma0[target].view);
    params = Params{ .dst_size = { static_cast<int32_t>(l0_w), static_cast<int32_t>(l0_h) }, .p = { 1, 0, 0, 0 } };
    dispatch(cmd, luma_pipeline, sets[2], l0_w, l0_h, &params);

    const bool had_history = history_valid;
    const int older = newest;
    // Two still pairs in a row (a menu, a text box waiting, a pause screen): this one is very likely the
    // same picture again, so no in-between frame is made or upscaled. That halves the GPU work of the
    // screen while nothing moves; continuous mode keeps every in-between frame as soon as anything does
    // (at most the first frame of new movement goes without one).
    const bool still = diff_ok && static_pairs >= 2;
    const bool make = generated_count != 0 && had_history && !still;
    if (diff_ok && had_history) {
        cmd.fillBuffer(diff_buffer.buffer, 0, sizeof(uint32_t), 0);
        const vk::MemoryBarrier clear_done{
            .srcAccessMask = vk::AccessFlagBits::eTransferWrite,
            .dstAccessMask = vk::AccessFlagBits::eShaderRead | vk::AccessFlagBits::eShaderWrite,
        };
        cmd.pipelineBarrier(vk::PipelineStageFlagBits::eTransfer, vk::PipelineStageFlagBits::eComputeShader, vk::DependencyFlags(), clear_done, {}, {});
        std::array<vk::DescriptorImageInfo, 2> images{
            vk::DescriptorImageInfo{ .imageView = luma0[older].view, .imageLayout = vk::ImageLayout::eGeneral },
            vk::DescriptorImageInfo{ .imageView = luma0[target].view, .imageLayout = vk::ImageLayout::eGeneral },
        };
        const vk::DescriptorBufferInfo buffer_info{ .buffer = diff_buffer.buffer, .offset = 0, .range = sizeof(uint32_t) };
        std::array<vk::WriteDescriptorSet, 3> writes{
            vk::WriteDescriptorSet{ .dstSet = diff_set, .dstBinding = 0, .descriptorCount = 1, .descriptorType = vk::DescriptorType::eCombinedImageSampler, .pImageInfo = &images[0] },
            vk::WriteDescriptorSet{ .dstSet = diff_set, .dstBinding = 1, .descriptorCount = 1, .descriptorType = vk::DescriptorType::eCombinedImageSampler, .pImageInfo = &images[1] },
            vk::WriteDescriptorSet{ .dstSet = diff_set, .dstBinding = 2, .descriptorCount = 1, .descriptorType = vk::DescriptorType::eStorageBuffer, .pBufferInfo = &buffer_info },
        };
        state.device.updateDescriptorSets(writes, {});
        // a change of about 1/255 in brightness counts (compression noise in still videos stays out)
        const Params diff_params{ .dst_size = { static_cast<int32_t>(l0_w), static_cast<int32_t>(l0_h) }, .p = { 1.5f / 255.0f, 0, 0, 0 } };
        cmd.bindPipeline(vk::PipelineBindPoint::eCompute, diff_pipeline);
        cmd.bindDescriptorSets(vk::PipelineBindPoint::eCompute, diff_pipeline_layout, 0, diff_set, {});
        cmd.pushConstants(diff_pipeline_layout, vk::ShaderStageFlagBits::eCompute, 0, sizeof(Params), &diff_params);
        cmd.dispatch((l0_w + group - 1) / group, (l0_h + group - 1) / group, 1);
        const vk::MemoryBarrier to_host{
            .srcAccessMask = vk::AccessFlagBits::eShaderWrite,
            .dstAccessMask = vk::AccessFlagBits::eHostRead,
        };
        cmd.pipelineBarrier(vk::PipelineStageFlagBits::eComputeShader, vk::PipelineStageFlagBits::eHost, vk::DependencyFlags(), to_host, {}, {});
        diff_pending = true;
    }
    newest = target;
    history_valid = true;
    if (still && !repeat_current) {
        // The same picture: nothing to make or upscale. It still goes to the screen at every slot, so
        // the frame rate and the refresh rhythm stay as they are (the counter dropped to 56-58 in
        // scenes that rest for a moment, and the pacing changed with it)
        if (generated_count)
            return { hist[target].view, generated_count == 2 ? hist[target].view : vk::ImageView{} };
        return {};
    }
    if (!make || repeat_current) {
        if (generated_count && continuous_frame_generation_enabled())
            return { hist[target].view, generated_count == 2 ? hist[target].view : vk::ImageView{} };
        return {};
    }
    if (generated_count == 2 && !intermediate[1].image) {
        intermediate[1] = vkutil::Image(hist_w, hist_h, vk::Format::eR8G8B8A8Unorm);
        intermediate[1].init_image(vk::ImageUsageFlagBits::eStorage | vk::ImageUsageFlagBits::eSampled);
        intermediate[1].transition_to_discard(cmd, vkutil::ImageLayout::StorageImage);
    }

    // motion: coarse, then finer from it
    write_set(sets[3], { luma0[older].view, luma0[target].view, luma0[target].view }, field0.view);
    params = Params{
        .src_size = { static_cast<int32_t>(l0_w), static_cast<int32_t>(l0_h) },
        .dst_size = { static_cast<int32_t>(blocks(l0_w)), static_cast<int32_t>(blocks(l0_h)) },
        .p = { coarse_radius, 0, motion_cost, 0 },
    };
    dispatch(cmd, motion_pipeline, sets[3], blocks(l0_w), blocks(l0_h), &params);

    write_set(sets[4], { luma1[older].view, luma1[target].view, field0.view }, field1.view);
    params = Params{
        .src_size = { static_cast<int32_t>(l1_w), static_cast<int32_t>(l1_h) },
        .dst_size = { static_cast<int32_t>(blocks(l1_w)), static_cast<int32_t>(blocks(l1_h)) },
        .p = { fine_radius, 1, motion_cost, 0 },
    };
    dispatch(cmd, motion_pipeline, sets[4], blocks(l1_w), blocks(l1_h), &params);

    write_set(sets[5], { field1.view, {}, {} }, field2.view);
    params = Params{ .dst_size = { static_cast<int32_t>(blocks(l1_w)), static_cast<int32_t>(blocks(l1_h)) } };
    dispatch(cmd, smooth_pipeline, sets[5], blocks(l1_w), blocks(l1_h), &params);

    // Reuse the motion search for every interpolation phase.
    std::array<vk::ImageView, 2> views{};
    for (unsigned i = 0; i < generated_count; ++i) {
        views[i] = intermediate[i].view;
        write_set(sets[6 + i], { hist[older].view, hist[target].view, field2.view }, views[i]);
        params = Params{
            .src_size = { static_cast<int32_t>(i + 1), static_cast<int32_t>(generated_count + 1) },
            .dst_size = { w, h },
            .p = { static_cast<float>(l1_w), static_cast<float>(l1_h), trust_from, trust_until },
        };
        dispatch(cmd, synth_pipeline, sets[6 + i], hist_w, hist_h, &params);
    }
    return views;
}

} // namespace renderer::vulkan
