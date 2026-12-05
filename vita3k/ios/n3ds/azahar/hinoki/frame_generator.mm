// Copyright 2026 Citra Emulator Project / Azahar Emulator Project
// Licensed under GPLv3 or any later version
// Refer to the LICENSE.txt file included.

// Frame generation for the native Metal renderer (3DS): makes the frame between two finished
// frames with Apple's low-latency frame interpolation (VideoToolbox, iOS 26). After Neroli's
// FrameGenerator.swift (https://github.com/JMillz269/Neroli), in Objective-C++ for Hinoki's core.
// The renderer draws each frame into a slot: a Metal texture pair (luma, chroma) on a pixel buffer,
// since the interpolation works on pixel buffers. Everything but the completion runs on the
// renderer's thread.

#ifdef ENABLE_METAL

#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <Metal/Metal.h>
#import <VideoToolbox/VideoToolbox.h>

#include <atomic>
#include <chrono>
#include <vector>

#include "common/logging/log.h"
#include "frame_generator.h"
#include "video_core/renderer_metal/renderer_metal.h"

namespace {

constexpr OSType kPixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange;
constexpr int kSlotCount = 4;

struct Slot {
    CVPixelBufferRef buffer = nullptr;
    id<MTLTexture> luma = nil;
    id<MTLTexture> chroma = nil;
};

std::vector<Slot> g_slots;
id g_processor = nil; // VTFrameProcessor, iOS 26
int64_t g_counter = 0;
std::atomic<int> g_failures{0};

void ReleaseSlots() {
    for (Slot& slot : g_slots) {
        if (slot.buffer != nullptr) {
            CVPixelBufferRelease(slot.buffer);
        }
    }
    g_slots.clear();
}

bool MakeSlot(id<MTLDevice> device, int width, int height, NSDictionary* required, Slot& out) {
    NSMutableDictionary* attributes = [required mutableCopy] ?: [NSMutableDictionary dictionary];
    attributes[(id)kCVPixelBufferPixelFormatTypeKey] = @(kPixelFormat);
    attributes[(id)kCVPixelBufferWidthKey] = @(width);
    attributes[(id)kCVPixelBufferHeightKey] = @(height);
    if (attributes[(id)kCVPixelBufferIOSurfacePropertiesKey] == nil) {
        attributes[(id)kCVPixelBufferIOSurfacePropertiesKey] = @{};
    }
    attributes[(id)kCVPixelBufferMetalCompatibilityKey] = @YES;
    CVPixelBufferRef buffer = nullptr;
    if (CVPixelBufferCreate(kCFAllocatorDefault, width, height, kPixelFormat,
                            (__bridge CFDictionaryRef)attributes, &buffer) != kCVReturnSuccess ||
        buffer == nullptr) {
        return false;
    }
    IOSurfaceRef surface = CVPixelBufferGetIOSurface(buffer);
    if (surface == nullptr) {
        CVPixelBufferRelease(buffer);
        return false;
    }
    // The renderer writes BT.709 video range; the processor reads the colours from these
    CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                          kCVImageBufferColorPrimaries_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                          kCVImageBufferTransferFunction_ITU_R_709_2,
                          kCVAttachmentMode_ShouldPropagate);
    CVBufferSetAttachment(buffer, kCVImageBufferYCbCrMatrixKey,
                          kCVImageBufferYCbCrMatrix_ITU_R_709_2, kCVAttachmentMode_ShouldPropagate);
    const auto plane = [&](size_t index, MTLPixelFormat format) -> id<MTLTexture> {
        MTLTextureDescriptor* descriptor = [MTLTextureDescriptor
            texture2DDescriptorWithPixelFormat:format
                                         width:CVPixelBufferGetWidthOfPlane(buffer, index)
                                        height:CVPixelBufferGetHeightOfPlane(buffer, index)
                                     mipmapped:NO];
        descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
        descriptor.storageMode = MTLStorageModeShared;
        return [device newTextureWithDescriptor:descriptor iosurface:surface plane:index];
    };
    out.luma = plane(0, MTLPixelFormatR8Unorm);
    out.chroma = plane(1, MTLPixelFormatRG8Unorm);
    if (out.luma == nil || out.chroma == nil) {
        CVPixelBufferRelease(buffer);
        return false;
    }
    out.buffer = buffer;
    return true;
}

bool Prepare(void* device_pointer, u32 width, u32 height) {
    ReleaseSlots();
    g_processor = nil;
    if (@available(iOS 26.0, *)) {
        id<MTLDevice> device = (__bridge id<MTLDevice>)device_pointer;
        if (![VTLowLatencyFrameInterpolationConfiguration isSupported]) {
            LOG_INFO(Render, "Frame generation: this device can't interpolate frames");
            return false;
        }
        VTLowLatencyFrameInterpolationConfiguration* configuration =
            [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:width
                                                                        frameHeight:height
                                                         numberOfInterpolatedFrames:1];
        if (configuration == nil) {
            LOG_WARNING(Render, "Frame generation: {}x{} frames are not taken", width, height);
            return false;
        }
        if (![configuration.frameSupportedPixelFormats containsObject:@(kPixelFormat)]) {
            LOG_WARNING(Render, "Frame generation: 4:2:0 YCbCr frames are not taken");
            return false;
        }
        NSMutableDictionary* attributes = [NSMutableDictionary dictionary];
        [attributes addEntriesFromDictionary:configuration.sourcePixelBufferAttributes];
        [attributes addEntriesFromDictionary:configuration.destinationPixelBufferAttributes];
        std::vector<Slot> created;
        for (int i = 0; i < kSlotCount; i++) {
            Slot slot;
            if (!MakeSlot(device, static_cast<int>(width), static_cast<int>(height), attributes,
                          slot)) {
                LOG_WARNING(Render, "Frame generation: could not make {}x{} buffers", width,
                            height);
                for (Slot& made : created) {
                    CVPixelBufferRelease(made.buffer);
                }
                return false;
            }
            created.push_back(slot);
        }
        VTFrameProcessor* processor = [[VTFrameProcessor alloc] init];
        NSError* error = nil;
        // Loads the model, which can take a moment
        if (![processor startSessionWithConfiguration:configuration error:&error]) {
            LOG_WARNING(Render, "Frame generation: starting failed: {}",
                        error ? [error.localizedDescription UTF8String] : "unknown error");
            for (Slot& made : created) {
                CVPixelBufferRelease(made.buffer);
            }
            return false;
        }
        LOG_INFO(Render, "Frame generation: interpolating {}x{} frames", width, height);
        g_slots = std::move(created);
        g_processor = processor;
        g_counter = 0;
        return true;
    }
    return false;
}

void* Texture(u32 slot, u32 plane) {
    if (slot >= g_slots.size()) {
        return nullptr;
    }
    return (__bridge void*)(plane == 0 ? g_slots[slot].luma : g_slots[slot].chroma);
}

bool Interpolate(u32 previous, u32 current, u32 destination, std::function<void(bool)> done) {
    if (@available(iOS 26.0, *)) {
        VTFrameProcessor* processor = g_processor;
        if (processor == nil || previous >= g_slots.size() || current >= g_slots.size() ||
            destination >= g_slots.size()) {
            return false;
        }
        // Increasing times, the made frame halfway between its neighbours
        const int64_t n = ++g_counter;
        VTFrameProcessorFrame* previous_frame = [[VTFrameProcessorFrame alloc]
                   initWithBuffer:g_slots[previous].buffer
            presentationTimeStamp:CMTimeMake(2 * (n - 1), 60)];
        VTFrameProcessorFrame* source_frame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:g_slots[current].buffer
                                    presentationTimeStamp:CMTimeMake(2 * n, 60)];
        VTFrameProcessorFrame* destination_frame =
            [[VTFrameProcessorFrame alloc] initWithBuffer:g_slots[destination].buffer
                                    presentationTimeStamp:CMTimeMake(2 * n - 1, 60)];
        if (previous_frame == nil || source_frame == nil || destination_frame == nil) {
            return false;
        }
        VTLowLatencyFrameInterpolationParameters* parameters =
            [[VTLowLatencyFrameInterpolationParameters alloc] initWithSourceFrame:source_frame
                                                                    previousFrame:previous_frame
                                                               interpolationPhase:@[ @0.5f ]
                                                                destinationFrames:@[ destination_frame ]];
        if (parameters == nil) {
            return false;
        }
        auto callback = std::make_shared<std::function<void(bool)>>(std::move(done));
        [processor processWithParameters:parameters
                       completionHandler:^(id<VTFrameProcessorParameters>, NSError* error) {
                         if (error != nil) {
                             const int failures = ++g_failures;
                             if (failures <= 3 || failures % 600 == 0) {
                                 LOG_WARNING(Render, "Frame generation: a frame failed ({}): {}",
                                             failures, [error.localizedDescription UTF8String]);
                             }
                         }
                         (*callback)(error == nil);
                       }];
        return true;
    }
    return false;
}

} // namespace

namespace Hinoki {

bool FrameGenerationSupported() {
    if (@available(iOS 26.0, *)) {
        return [VTLowLatencyFrameInterpolationConfiguration isSupported];
    }
    return false;
}

void WarmUpFrameGeneration() {
    static std::atomic<bool> started{false};
    if (!FrameGenerationSupported() || started.exchange(true)) {
        return;
    }
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
      if (@available(iOS 26.0, *)) {
          VTLowLatencyFrameInterpolationConfiguration* configuration =
              [[VTLowLatencyFrameInterpolationConfiguration alloc] initWithFrameWidth:640
                                                                          frameHeight:384
                                                           numberOfInterpolatedFrames:1];
          if (configuration == nil) {
              return;
          }
          const auto began = std::chrono::steady_clock::now();
          VTFrameProcessor* processor = [[VTFrameProcessor alloc] init];
          NSError* error = nil;
          if ([processor startSessionWithConfiguration:configuration error:&error]) {
              [processor endSession];
              LOG_INFO(Render, "Frame generation: model loaded ahead in {} ms",
                       std::chrono::duration_cast<std::chrono::milliseconds>(
                           std::chrono::steady_clock::now() - began)
                           .count());
          }
      }
    });
}

void InstallFrameGenerator() {
    if (!FrameGenerationSupported()) {
        LOG_INFO(Render, "Frame generation (3DS): needs iOS 26 and a device that supports it");
        return;
    }
    Metal::FrameGeneratorHooks hooks;
    hooks.prepare = &Prepare;
    hooks.texture = &Texture;
    hooks.interpolate = &Interpolate;
    Metal::SetFrameGeneratorHooks(std::move(hooks));
}

} // namespace Hinoki

#else

#include "frame_generator.h"

namespace Hinoki {
bool FrameGenerationSupported() {
    return false;
}
void WarmUpFrameGeneration() {}
void InstallFrameGenerator() {}
} // namespace Hinoki

#endif
