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

// The Metal side of the MetalFX screen filter. Only plain C types cross this line: the Objective-C++
// file can't include the emulator's headers (Apple's MacTypes.h has a `Ptr` of its own) and the
// emulator's files can't include Metal's.

// the includer has the Vulkan headers already (vkutil turns on the beta extensions first)
#include <vulkan/vulkan_core.h>

#include <cstdint>

namespace renderer::vulkan::metalfx {

struct Context;

// MetalFX's spatial scaler exists on this OS and GPU
bool available();

// Takes MoltenVK's Metal device and the shared event behind `timeline` (a timeline semaphore made
// exportable as a shared event), and makes a Metal queue. Null if something is missing; `error` says what
Context *create(VkDevice device, PFN_vkGetDeviceProcAddr get_proc, VkSemaphore timeline, const char **error);
// Waits for the Metal queue, then frees everything
void destroy(Context *context);
// Ends every wait on the shared timeline, on either side, before teardown: a wait for a value the
// other side will never signal (a frame dropped when the game stopped) otherwise held the GPU until
// Metal gave up, 10 seconds into Quit
void release_waits(Context *context);

// The Metal textures behind these images (made exportable as Metal textures)
bool set_output(Context *context, VkImage image);
bool set_input(Context *context, VkImage image);
// Makes the scaler for these sizes (false if MetalFX refuses them or the textures don't fit it)
bool make_scaler(Context *context, uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h);
bool has_scaler(Context *context);
void drop_scaler(Context *context);

// On the Metal queue: wait for the event to reach `wait`, scale input into output, signal `signal`
bool encode(Context *context, uint64_t wait, uint64_t signal, uint32_t in_w, uint32_t in_h);

} // namespace renderer::vulkan::metalfx
