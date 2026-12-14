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

#include <renderer/gxm_types.h>
#include <renderer/metal/state.h>

struct Config;
struct MemState;

namespace renderer::metal {

// Whether this build has the Metal renderer (Apple platforms with Metal)
bool available();

bool create(std::unique_ptr<renderer::State> &state, const Config &config);
bool create(MetalState &state, std::unique_ptr<Context> &context, MemState &mem);
bool create(MetalState &state, std::unique_ptr<RenderTarget> &rt, const SceGxmRenderTargetParams &params, const FeatureState &features);
void destroy(MetalState &state, std::unique_ptr<RenderTarget> &rt);
bool create(std::unique_ptr<VertexProgram> &vp, MetalState &state, const SceGxmProgram &program);
bool create(std::unique_ptr<FragmentProgram> &fp, MetalState &state, const SceGxmProgram &program, const SceGxmBlendInfo *blend);

void set_context(MetalContext &context, MemState &mem, MetalRenderTarget *rt, const FeatureState &features);
// The scene ends: everything recorded for it goes to the GPU
// Closes the scene. With surface sync, its surface goes to game memory when the GPU is done with it,
// and the notifications are signaled after that (true: they were taken, the caller doesn't signal them)
bool end_scene(MetalContext &context, const SceGxmNotification *vertex_notification, const SceGxmNotification *fragment_notification);
void mid_scene_flush(MetalContext &context);
void new_frame(MetalContext &context);

void draw(MetalContext &context, SceGxmPrimitiveType type, SceGxmIndexFormat format,
    Ptr<void> indices, size_t count, uint32_t instance_count, MemState &mem, const Config &config, int32_t base_vertex);

void set_uniform_buffer(MetalContext &context, MemState &mem, const ShaderProgram *program, bool vertex_shader, int block_num, int size, Ptr<uint8_t> data);
void sync_texture(MetalContext &context, MemState &mem, std::size_t index, SceGxmTexture texture, const Config &config);
void sync_viewport_flat(MetalContext &context);
void sync_viewport_real(MetalContext &context, float xOffset, float yOffset, float zOffset, float xScale, float yScale, float zScale);
void sync_clipping(MetalContext &context);
void refresh_pipeline(MetalContext &context);
// visibility (occlusion) queries: Metal counts the samples, the results go to the game's buffer when the scene ends
void sync_visibility_buffer(MetalContext &context, Ptr<uint32_t> buffer, uint32_t stride);
void sync_visibility_index(MetalContext &context, bool enable, uint32_t index, bool is_increment);

} // namespace renderer::metal
