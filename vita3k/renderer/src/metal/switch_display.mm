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

#include "metal_impl.h"

#include <renderer/metal/switch_display.h>

#include <util/log.h>
#include <util/presentation.h>

#import <QuartzCore/QuartzCore.h>

#include <algorithm>
#include <cmath>

namespace renderer::metal::switch_display {

namespace {

// Draws a texture over the whole render area (a strip of 4 vertices)
const char *shader_source = R"(
#include <metal_stdlib>
using namespace metal;
struct Out {
    float4 position [[position]];
    float2 uv;
};
vertex Out switch_vs(uint vid [[vertex_id]]) {
    const float2 corner = float2((vid & 1) ? 1.0 : 0.0, (vid & 2) ? 1.0 : 0.0);
    Out out;
    out.position = float4(corner.x * 2.0 - 1.0, 1.0 - corner.y * 2.0, 0.0, 1.0);
    out.uv = corner;
    return out;
}
fragment float4 switch_fs(Out in [[stage_in]], texture2d<float> picture [[texture(0)]], sampler filter [[sampler(0)]]) {
    return float4(picture.sample(filter, in.uv).rgb, 1.0);
}
)";

struct Scaler {
    id<MTLFXSpatialScaler> scaler = nil;
    id<MTLTexture> output = nil;
    NSUInteger in_w = 0, in_h = 0, out_w = 0, out_h = 0;
    MTLPixelFormat format = MTLPixelFormatInvalid;
    unsigned backoff = 0;
};

struct Counters {
    std::atomic<unsigned> given{ 0 }, shown{ 0 }, made{ 0 }, full{ 0 }, late{ 0 }, no_screen{ 0 };
    std::atomic<unsigned> longest_gap_us{ 0 };
};

struct Display {
    CAMetalLayer *layer = nil;
    id<MTLDevice> device = nil;
    id<MTLCommandQueue> queue = nil;
    id<MTLRenderPipelineState> pipeline = nil;
    id<MTLSamplerState> linear = nil;
    Options options;
    fs::path assets;

    // pictures are shown here, one after the other: waiting for the screen never holds up the game
    dispatch_queue_t work = nil;
    // command buffers the GPU has not finished
    dispatch_semaphore_t in_flight = nil;
    std::atomic<int> waiting{ 0 }; // pictures handed over that `work` has not started
    std::array<std::atomic<bool>, SLOTS> busy{};
    std::atomic<bool> closed{ false };

    // only used on `work`
    std::unique_ptr<MetalFrameGenerator> generator;
    bool generator_tried = false;
    Scaler real, made;

    std::atomic<unsigned> screen_w{ 0 }, screen_h{ 0 };

    std::mutex rate_mutex;
    CFTimeInterval window_start = 0, last_shown = 0;
    unsigned window_frames = 0;
    double shown_rate = 0;
    Counters counters;

    void note_shown(CFTimeInterval time) {
        const std::lock_guard lock(rate_mutex);
        if (time <= last_shown)
            return;
        const double gap = time - last_shown;
        if (last_shown == 0 || gap > 1.0) {
            window_start = time;
            window_frames = 0;
            shown_rate = 0;
        } else {
            const auto gap_us = static_cast<unsigned>(gap * 1e6);
            if (gap_us > counters.longest_gap_us.load(std::memory_order_relaxed))
                counters.longest_gap_us.store(gap_us, std::memory_order_relaxed);
            window_frames++;
            if (time - window_start >= 0.5) {
                shown_rate = window_frames / (time - window_start);
                window_frames = 0;
                window_start = time;
            }
        }
        last_shown = time;
    }

    bool may_present() const {
        return !closed.load(std::memory_order_acquire) && (!options.can_present || options.can_present());
    }
};

std::mutex current_mutex;
std::shared_ptr<Display> current;

std::shared_ptr<Display> get() {
    const std::lock_guard lock(current_mutex);
    return current;
}

id<MTLTexture> upscale(Display &display, Scaler &entry, id<MTLCommandBuffer> commands, id<MTLTexture> source) {
    const NSUInteger out_w = display.screen_w.load(), out_h = display.screen_h.load();
    if (source.width >= out_w || source.height >= out_h)
        return nil;
    if (@available(iOS 16.0, macOS 13.0, *)) {
        const bool changed = entry.in_w != source.width || entry.in_h != source.height || entry.out_w != out_w
            || entry.out_h != out_h || entry.format != source.pixelFormat;
        if (changed) {
            entry = {};
            entry.in_w = source.width;
            entry.in_h = source.height;
            entry.out_w = out_w;
            entry.out_h = out_h;
            entry.format = source.pixelFormat;
        } else if (entry.backoff) {
            entry.backoff--;
            return nil;
        }
        if (!entry.scaler) {
            MTLFXSpatialScalerDescriptor *descriptor = [MTLFXSpatialScalerDescriptor new];
            descriptor.inputWidth = entry.in_w;
            descriptor.inputHeight = entry.in_h;
            descriptor.outputWidth = out_w;
            descriptor.outputHeight = out_h;
            descriptor.colorTextureFormat = entry.format;
            descriptor.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
            descriptor.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
            entry.scaler = [descriptor newSpatialScalerWithDevice:display.device];
            if (entry.scaler) {
                MTLTextureDescriptor *output = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:out_w height:out_h mipmapped:NO];
                output.usage = entry.scaler.outputTextureUsage | MTLTextureUsageShaderRead;
                output.storageMode = MTLStorageModePrivate;
                entry.output = [display.device newTextureWithDescriptor:output];
            }
            if (!entry.scaler || !entry.output) {
                LOG_WARN("Switch display: MetalFX refused {}x{} to {}x{}", entry.in_w, entry.in_h, out_w, out_h);
                entry.scaler = nil;
                entry.output = nil;
                entry.backoff = 600;
                return nil;
            }
            LOG_INFO("Switch display: MetalFX {}x{} to {}x{}", entry.in_w, entry.in_h, out_w, out_h);
        }
        const MTLTextureUsage needed = entry.scaler.colorTextureUsage;
        // (a texture of unknown usage may be used for anything)
        if (source.usage != MTLTextureUsageUnknown && (source.usage & needed) != needed) {
            LOG_WARN("Switch display: MetalFX can't read the game's pictures (usage {:#x}, needs {:#x})",
                static_cast<unsigned>(source.usage), static_cast<unsigned>(needed));
            entry.backoff = 600;
            return nil;
        }
        entry.scaler.colorTexture = source;
        entry.scaler.outputTexture = entry.output;
        entry.scaler.inputContentWidth = entry.in_w;
        entry.scaler.inputContentHeight = entry.in_h;
        [entry.scaler encodeToCommandBuffer:commands];
        return entry.output;
    }
    return nil;
}

// Encodes one picture onto the next drawable. False when there was no screen for it.
bool present(const std::shared_ptr<Display> &display, id<MTLCommandBuffer> commands, id<MTLTexture> picture, bool generated,
    bool interpolated, double minimum) {
    if (display->options.upscale) {
        if (id<MTLTexture> bigger = upscale(*display, generated ? display->made : display->real, commands, picture))
            picture = bigger;
    }
    id<CAMetalDrawable> drawable = display->may_present() ? [display->layer nextDrawable] : nil;
    if (!drawable || !display->may_present()) {
        display->counters.no_screen++;
        return false;
    }
    MTLRenderPassDescriptor *pass = [MTLRenderPassDescriptor renderPassDescriptor];
    pass.colorAttachments[0].texture = drawable.texture;
    pass.colorAttachments[0].loadAction = MTLLoadActionDontCare;
    pass.colorAttachments[0].storeAction = MTLStoreActionStore;
    id<MTLRenderCommandEncoder> encoder = [commands renderCommandEncoderWithDescriptor:pass];
    if (!encoder)
        return false;
    [encoder setRenderPipelineState:display->pipeline];
    [encoder setFragmentTexture:picture atIndex:0];
    [encoder setFragmentSamplerState:display->linear atIndex:0];
    [encoder drawPrimitives:MTLPrimitiveTypeTriangleStrip vertexStart:0 vertexCount:4];
    [encoder endEncoding];
    const std::weak_ptr<Display> weak = display;
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
        const auto owner = weak.lock();
        if (!owner || shown.presentedTime <= 0)
            return;
        owner->counters.shown++;
        if (interpolated)
            owner->counters.made++;
        owner->note_shown(shown.presentedTime);
    }];
    if (minimum > 0)
        [commands presentDrawable:drawable afterMinimumDuration:minimum];
    else
        [commands presentDrawable:drawable];
    return true;
}

void show_on_queue(const std::shared_ptr<Display> &display, int slot, id<MTLTexture> texture, std::chrono::steady_clock::time_point time) {
    display->waiting--;
    const auto release = [&] { display->busy[slot].store(false, std::memory_order_release); };
    // A newer picture is already here and another one behind it: this one would only add delay
    if (!display->may_present() || display->waiting.load() >= 2) {
        if (display->generator)
            display->generator->reset();
        if (!display->closed.load())
            display->counters.late++;
        return release();
    }

    const NSProcessInfo *process = NSProcessInfo.processInfo;
    const bool cool = process.thermalState < NSProcessInfoThermalStateSerious && !process.lowPowerModeEnabled;
    unsigned slots = 0;
    if (display->options.generate && !display->generator_tried) {
        display->generator_tried = true;
        auto generator = std::make_unique<MetalFrameGenerator>(display->device, display->assets, true);
        if (generator->ready())
            display->generator = std::move(generator);
    }
    const unsigned refresh_hz = std::clamp(presentation::refresh_hz().load(std::memory_order_relaxed), 60u, 120u);
    const unsigned target_hz = display->options.target_hz;
    if (display->generator) {
        if (cool)
            slots = display->generator->new_frame(time, refresh_hz, target_hz);
        else
            display->generator->reset();
        // the game is ahead of the screen: its own pictures come first
        if (display->waiting.load() >= 1)
            slots = 0;
    }

    if (dispatch_semaphore_wait(display->in_flight, dispatch_time(DISPATCH_TIME_NOW, 250 * NSEC_PER_MSEC))) {
        display->counters.late++;
        return release();
    }
    id<MTLCommandBuffer> commands = [display->queue commandBuffer];
    if (!commands) {
        dispatch_semaphore_signal(display->in_flight);
        return release();
    }
    commands.label = @"Switch picture";
    std::array<id<MTLTexture>, MetalFrameGenerator::max_generated> between{};
    bool interpolated = false;
    if (display->generator && cool)
        between = display->generator->record(commands, texture, 0, static_cast<uint32_t>(texture.width),
            static_cast<uint32_t>(texture.height), slots, interpolated);
    // Each picture stays for one refresh of the display at least: the in-between ones and the game's
    // own one are handed over together
    const double minimum = slots && between[0] ? 0.92 / (target_hz == 60 ? 60 : refresh_hz) : 0.0;
    for (unsigned i = 0; i < slots && between[i]; i++) {
        if (!present(display, commands, between[i], true, interpolated, minimum))
            break;
        id<MTLCommandBuffer> next = [display->queue commandBuffer];
        if (!next)
            break;
        next.label = @"Switch picture";
        [commands commit];
        commands = next;
    }
    present(display, commands, texture, false, false, minimum);
    // (a copy of its own: the block outlives this call, and keeps the display until the GPU is done)
    const std::shared_ptr<Display> owner = display;
    [commands addCompletedHandler:^(id<MTLCommandBuffer>) {
        owner->busy[slot].store(false, std::memory_order_release);
        dispatch_semaphore_signal(owner->in_flight);
    }];
    [commands commit];
}

void place(Display &display, CAMetalLayer *base) {
    const CGRect bounds = base.bounds;
    if (bounds.size.width <= 0 || bounds.size.height <= 0)
        return;
    // the largest 16:9 area, in the middle
    const double wide = std::min<double>(bounds.size.width, bounds.size.height * 16.0 / 9.0);
    const double high = wide * 9.0 / 16.0;
    const CGRect frame = CGRectMake(bounds.origin.x + (bounds.size.width - wide) / 2, bounds.origin.y + (bounds.size.height - high) / 2, wide, high);
    const CGFloat scale = base.contentsScale > 0 ? base.contentsScale : 1;
    double height = frame.size.height * scale;
    if (display.options.output_height)
        height = std::min(height, static_cast<double>(display.options.output_height));
    // whole pixels, 16:9
    const unsigned h = std::max(2u, static_cast<unsigned>(std::lround(height)) & ~1u);
    const unsigned w = std::max(2u, static_cast<unsigned>(std::lround(h * 16.0 / 9.0)) & ~1u);
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    display.layer.frame = frame;
    if (display.screen_w.load() != w || display.screen_h.load() != h) {
        display.layer.drawableSize = CGSizeMake(w, h);
        display.screen_w = w;
        display.screen_h = h;
    }
    [CATransaction commit];
}

} // namespace

bool open(void *layer, const Options &options, const std::string &assets) {
    close();
    CAMetalLayer *base = (__bridge CAMetalLayer *)layer;
    if (!base || (!options.generate && !options.upscale))
        return false;
    auto display = std::make_shared<Display>();
    display->options = options;
    display->assets = fs::path(assets);
    // the core's textures belong to the device MoltenVK chose: the only one there is
    display->device = base.device ? base.device : MTLCreateSystemDefaultDevice();
    display->queue = [display->device newCommandQueue];
    if (!display->queue)
        return false;
    display->queue.label = @"Hinoki Switch display";
    if (display->options.upscale) {
        bool supported = false;
        if (@available(iOS 16.0, macOS 13.0, *))
            supported = [MTLFXSpatialScalerDescriptor supportsDevice:display->device];
        display->options.upscale = supported;
        if (!supported && !options.generate)
            return false;
    }
    NSError *error = nil;
    id<MTLLibrary> library = [display->device newLibraryWithSource:[NSString stringWithUTF8String:shader_source] options:nil error:&error];
    MTLRenderPipelineDescriptor *descriptor = [MTLRenderPipelineDescriptor new];
    descriptor.vertexFunction = [library newFunctionWithName:@"switch_vs"];
    descriptor.fragmentFunction = [library newFunctionWithName:@"switch_fs"];
    descriptor.colorAttachments[0].pixelFormat = MTLPixelFormatBGRA8Unorm;
    if (descriptor.vertexFunction && descriptor.fragmentFunction)
        display->pipeline = [display->device newRenderPipelineStateWithDescriptor:descriptor error:&error];
    MTLSamplerDescriptor *sampler = [MTLSamplerDescriptor new];
    sampler.minFilter = MTLSamplerMinMagFilterLinear;
    sampler.magFilter = MTLSamplerMinMagFilterLinear;
    display->linear = [display->device newSamplerStateWithDescriptor:sampler];
    if (!display->pipeline || !display->linear) {
        LOG_ERROR("Switch display: could not be prepared: {}", error ? error.localizedDescription.UTF8String : "unknown error");
        return false;
    }
    display->work = dispatch_queue_create("Hinoki Switch display",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    display->in_flight = dispatch_semaphore_create(3);

    display->layer = [CAMetalLayer layer];
    display->layer.device = display->device;
    display->layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    display->layer.framebufferOnly = YES;
    display->layer.opaque = YES;
    display->layer.maximumDrawableCount = 3;
    place(*display, base);
    [base addSublayer:display->layer];
    LOG_INFO("Switch display: {}x{}{}{}, target {}", display->screen_w.load(), display->screen_h.load(), display->options.generate ? ", frame generation" : "",
        display->options.upscale ? ", MetalFX" : "", options.target_hz ? std::to_string(options.target_hz) + " Hz" : "the display's rate");
    const std::lock_guard lock(current_mutex);
    current = std::move(display);
    return true;
}

void layout(void *layer) {
    if (const auto display = get())
        place(*display, (__bridge CAMetalLayer *)layer);
}

void close() {
    std::shared_ptr<Display> display;
    {
        const std::lock_guard lock(current_mutex);
        display = std::move(current);
        current.reset();
    }
    if (!display)
        return;
    display->closed.store(true, std::memory_order_release);
    // What is still on its way finishes by itself: the blocks keep the display
    [display->layer removeFromSuperlayer];
}

bool active() {
    return get() != nullptr;
}

void give_up() {
    std::shared_ptr<Display> display;
    {
        const std::lock_guard lock(current_mutex);
        display = std::move(current);
        current.reset();
    }
    if (!display)
        return;
    LOG_WARN("Switch display: the core could not hand over its pictures, it shows them by itself");
    display->closed.store(true, std::memory_order_release);
    dispatch_async(dispatch_get_main_queue(), ^{
        [display->layer removeFromSuperlayer];
    });
}

void picture_size(unsigned source_width, unsigned source_height, unsigned &width, unsigned &height) {
    const auto display = get();
    const unsigned out_w = display ? display->screen_w.load() : 0, out_h = display ? display->screen_h.load() : 0;
    width = out_w ? out_w : 1280;
    height = out_h ? out_h : 720;
    // MetalFX takes the picture as the game drew it. Without it the core scales, with the filter
    // chosen in the settings.
    if (!display || !display->options.upscale || source_height < 180 || source_height >= height)
        return;
    height = (source_height + 1) & ~1u;
    width = static_cast<unsigned>(std::lround(height * 16.0 / 9.0)) & ~1u;
}

int take() {
    const auto display = get();
    if (!display)
        return -1;
    for (int i = 0; i < SLOTS; i++) {
        bool expected = false;
        if (display->busy[i].compare_exchange_strong(expected, true, std::memory_order_acquire))
            return i;
    }
    display->counters.full++;
    return -1;
}

void give_back(int slot) {
    if (const auto display = get(); display && slot >= 0 && slot < SLOTS)
        display->busy[slot].store(false, std::memory_order_release);
}

void show(int slot, void *texture, int64_t time_ns) {
    const auto display = get();
    if (!display || slot < 0 || slot >= SLOTS)
        return;
    id<MTLTexture> picture = (__bridge id<MTLTexture>)texture;
    if (!picture)
        return give_back(slot);
    display->counters.given++;
    display->waiting++;
    const std::chrono::steady_clock::time_point time{ std::chrono::nanoseconds(time_ns) };
    dispatch_async(display->work, ^{
        @autoreleasepool {
            show_on_queue(display, slot, picture, time);
        }
    });
}

double rate() {
    const auto display = get();
    if (!display)
        return 0;
    const std::lock_guard lock(display->rate_mutex);
    return CACurrentMediaTime() - display->last_shown < 1.0 ? display->shown_rate : 0;
}

std::string report() {
    const auto display = get();
    if (!display)
        return {};
    auto &c = display->counters;
    return fmt::format("{} pictures from the game, {} shown ({} made), longest gap {:.1f} ms, skipped: {} no slot, {} late, {} no screen",
        c.given.exchange(0), c.shown.exchange(0), c.made.exchange(0), c.longest_gap_us.exchange(0) / 1000.0, c.full.exchange(0),
        c.late.exchange(0), c.no_screen.exchange(0));
}

} // namespace renderer::metal::switch_display
