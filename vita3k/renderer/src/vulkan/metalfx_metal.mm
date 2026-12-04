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

// Built with ARC. See metalfx_filter.cpp for the order of the GPU work.

#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>

#define VK_USE_PLATFORM_METAL_EXT
#include <vulkan/vulkan_core.h>
#include <vulkan/vulkan_metal.h>

#include "metalfx_metal.h"

namespace renderer::vulkan::metalfx {

struct Context {
    VkDevice device = VK_NULL_HANDLE;
    PFN_vkExportMetalObjectsEXT exporter = nullptr;
    id<MTLDevice> mtl_device = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLSharedEvent> event = nil;
    id<MTLTexture> input = nil;
    id<MTLTexture> output = nil;
    id scaler = nil; // id<MTLFXSpatialScaler> (iOS 16+)
};

namespace {

id<MTLTexture> metal_texture(Context *context, VkImage image) {
    VkExportMetalTextureInfoEXT texture_info{
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT,
        .pNext = nullptr,
        .image = image,
        .imageView = VK_NULL_HANDLE,
        .bufferView = VK_NULL_HANDLE,
        .plane = VK_IMAGE_ASPECT_PLANE_0_BIT,
        .mtlTexture = nil,
    };
    VkExportMetalObjectsInfoEXT info{
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT,
        .pNext = &texture_info,
    };
    context->exporter(context->device, &info);
    return texture_info.mtlTexture;
}

} // namespace

bool available() {
    if (@available(iOS 16.0, macOS 13.0, *)) {
        if (NSClassFromString(@"MTLFXSpatialScalerDescriptor") == nil)
            return false;
        id<MTLDevice> device = MTLCreateSystemDefaultDevice();
        if (!device)
            return false;
        if ([MTLFXSpatialScalerDescriptor respondsToSelector:@selector(supportsDevice:)])
            return [MTLFXSpatialScalerDescriptor supportsDevice:device];
        return true;
    }
    return false;
}

Context *create(VkDevice device, PFN_vkGetDeviceProcAddr get_proc, VkSemaphore timeline, const char **error) {
    auto exporter = reinterpret_cast<PFN_vkExportMetalObjectsEXT>(get_proc(device, "vkExportMetalObjectsEXT"));
    if (!exporter) {
        *error = "vkExportMetalObjectsEXT is missing";
        return nullptr;
    }
    VkExportMetalSharedEventInfoEXT event_info{
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_SHARED_EVENT_INFO_EXT,
        .pNext = nullptr,
        .semaphore = timeline,
        .event = VK_NULL_HANDLE,
        .mtlSharedEvent = nil,
    };
    VkExportMetalDeviceInfoEXT device_info{
        .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_DEVICE_INFO_EXT,
        .pNext = &event_info,
        .mtlDevice = nil,
    };
    VkExportMetalObjectsInfoEXT objects{ .sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT, .pNext = &device_info };
    exporter(device, &objects);
    if (!device_info.mtlDevice || !event_info.mtlSharedEvent) {
        *error = !device_info.mtlDevice ? "MoltenVK gave no Metal device" : "MoltenVK gave no shared event for the timeline semaphore";
        return nullptr;
    }
    auto *context = new Context;
    context->device = device;
    context->exporter = exporter;
    context->mtl_device = device_info.mtlDevice;
    context->event = event_info.mtlSharedEvent;
    context->queue = [context->mtl_device newCommandQueue];
    context->queue.label = @"Hinoki MetalFX";
    return context;
}

void destroy(Context *context) {
    if (!context)
        return;
    if (context->queue) {
        id<MTLCommandBuffer> last = [context->queue commandBuffer];
        [last commit];
        [last waitUntilCompleted];
    }
    delete context;
}

bool set_output(Context *context, VkImage image) {
    context->output = metal_texture(context, image);
    context->scaler = nil;
    return context->output != nil;
}

bool set_input(Context *context, VkImage image) {
    context->input = metal_texture(context, image);
    context->scaler = nil;
    return context->input != nil;
}

bool make_scaler(Context *context, uint32_t in_w, uint32_t in_h, uint32_t out_w, uint32_t out_h) {
    context->scaler = nil;
    if (@available(iOS 16.0, macOS 13.0, *)) {
        if (!context->input || !context->output)
            return false;
        MTLFXSpatialScalerDescriptor *descriptor = [MTLFXSpatialScalerDescriptor new];
        descriptor.inputWidth = in_w;
        descriptor.inputHeight = in_h;
        descriptor.outputWidth = out_w;
        descriptor.outputHeight = out_h;
        descriptor.colorTextureFormat = MTLPixelFormatRGBA8Unorm;
        descriptor.outputTextureFormat = MTLPixelFormatRGBA8Unorm;
        descriptor.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        id<MTLFXSpatialScaler> scaler = [descriptor newSpatialScalerWithDevice:context->mtl_device];
        if (!scaler)
            return false;
        // the textures must allow what the scaler does with them
        if ((context->input.usage & scaler.colorTextureUsage) != scaler.colorTextureUsage
            || (context->output.usage & scaler.outputTextureUsage) != scaler.outputTextureUsage)
            return false;
        context->scaler = scaler;
        return true;
    }
    return false;
}

bool has_scaler(Context *context) {
    return context && context->scaler != nil;
}

void drop_scaler(Context *context) {
    context->scaler = nil;
}

void encode(Context *context, uint64_t wait, uint64_t signal, uint32_t in_w, uint32_t in_h) {
    if (@available(iOS 16.0, macOS 13.0, *)) {
        @autoreleasepool {
            id<MTLFXSpatialScaler> scaler = context->scaler;
            id<MTLCommandBuffer> metal_cmd = [context->queue commandBuffer];
            [metal_cmd encodeWaitForEvent:context->event value:wait];
            if (scaler) {
                scaler.inputContentWidth = in_w;
                scaler.inputContentHeight = in_h;
                scaler.colorTexture = context->input;
                scaler.outputTexture = context->output;
                [scaler encodeToCommandBuffer:metal_cmd];
            }
            // signalled even without a scaler, so Vulkan's wait always ends
            [metal_cmd encodeSignalEvent:context->event value:signal];
            [metal_cmd commit];
        }
    }
}

} // namespace renderer::vulkan::metalfx
