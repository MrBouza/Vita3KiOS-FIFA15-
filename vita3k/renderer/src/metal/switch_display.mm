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

#include <renderer/metal/picture_clock.h>
#include <renderer/metal/switch_display.h>

#include <util/log.h>

#import <QuartzCore/QuartzCore.h>

#include <algorithm>
#include <cmath>
#include <deque>
#include <vector>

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

// the push constants of the fg_*.comp shaders
struct Params {
    int32_t src_offset[2];
    int32_t src_size[2];
    int32_t tex_size[2];
    int32_t dst_size[2];
    float p[4];
};
static_assert(sizeof(Params) == 48);

constexpr int LEVELS = 4;
constexpr std::array<uint32_t, LEVELS> LEVEL_WIDTH = { 480, 240, 120, 60 };

uint32_t blocks(uint32_t size) {
    return std::max(1u, (size + 3) / 4);
}

// What the motion search needs of one picture. One for each slot: a slot is only used again when the GPU
// is done with everything that was made from it.
struct Analysis {
    std::array<id<MTLTexture>, LEVELS> luma{};
    std::array<id<MTLTexture>, LEVELS> field{}, smooth{};
    NSUInteger w = 0, h = 0;
};

struct Picture {
    uint64_t number = 0;
    uint64_t motion_from = 0; // the picture its motion was searched against, 0: none
    int slot = -1;
    id<MTLTexture> texture = nil;
};

struct Kernels {
    id<MTLComputePipelineState> luma = nil, motion = nil, smooth = nil, select = nil, blend = nil;
    bool ready() const {
        return luma && motion && smooth && select && blend;
    }
};

struct Counters {
    std::atomic<unsigned> given{ 0 }, shown{ 0 }, made{ 0 }, full{ 0 }, late{ 0 }, no_screen{ 0 };
    std::atomic<unsigned> longest_gap_us{ 0 };
    std::atomic<uint64_t> gpu_us{ 0 }; // of the display's own work
    std::atomic<uint64_t> gpu_total_us{ 0 };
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
    Kernels kernels;
    bool kernels_tried = false;
    PictureClock clock;
    std::deque<Picture> pictures; // of the game, oldest first
    std::array<Analysis, SLOTS> analysis;
    id<MTLTexture> chosen = nil;
    std::array<id<MTLTexture>, 2> between{};
    unsigned between_index = 0;
    uint64_t next_id = 1, last_shown_id = 0;
    Scaler real, made;

    // MetalFX steps aside while the GPU has no room for it
    unsigned judged = 0, rest = 0, rest_length = 300;
    uint64_t judged_gpu_us = 0;

    // the display's refreshes (link thread)
    std::atomic<bool> making{ false }, tick_waiting{ false };
    std::atomic<double> refresh{ 1.0 / 60.0 };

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

bool room_for_metalfx(Display &display);

// Encodes one picture onto the next drawable. False when there was no screen for it.
bool present(const std::shared_ptr<Display> &display, id<MTLCommandBuffer> commands, id<MTLTexture> picture, bool made) {
    if (display->options.upscale && room_for_metalfx(*display)) {
        if (id<MTLTexture> bigger = upscale(*display, made ? display->made : display->real, commands, picture))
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
        if (made)
            owner->counters.made++;
        owner->note_shown(shown.presentedTime);
    }];
    [commands presentDrawable:drawable];
    return true;
}

void finish(const std::shared_ptr<Display> &display, id<MTLCommandBuffer> commands, std::vector<int> free_slots) {
    // (copies of its own: the block outlives this call, and keeps the display until the GPU is done)
    const std::shared_ptr<Display> owner = display;
    [commands addCompletedHandler:^(id<MTLCommandBuffer> done) {
        for (const int slot : free_slots)
            owner->busy[slot].store(false, std::memory_order_release);
        const double seconds = done.GPUEndTime - done.GPUStartTime;
        if (seconds > 0 && seconds < 1) {
            owner->counters.gpu_us += static_cast<uint64_t>(seconds * 1e6);
            owner->counters.gpu_total_us += static_cast<uint64_t>(seconds * 1e6);
        }
        dispatch_semaphore_signal(owner->in_flight);
    }];
    [commands commit];
}

id<MTLCommandBuffer> begin(const std::shared_ptr<Display> &display, int64_t patience_ms) {
    if (dispatch_semaphore_wait(display->in_flight, dispatch_time(DISPATCH_TIME_NOW, patience_ms * NSEC_PER_MSEC)))
        return nil;
    id<MTLCommandBuffer> commands = [display->queue commandBuffer];
    if (!commands)
        dispatch_semaphore_signal(display->in_flight);
    commands.label = @"Switch picture";
    return commands;
}

// All pictures kept for the in-between ones go back, after what the GPU still does with them
void let_go(const std::shared_ptr<Display> &display, std::vector<int> also = {}) {
    for (const Picture &picture : display->pictures)
        also.push_back(picture.slot);
    display->pictures.clear();
    if (also.empty())
        return;
    if (id<MTLCommandBuffer> commands = begin(display, 1000))
        return finish(display, commands, std::move(also));
    for (const int slot : also)
        display->busy[slot].store(false, std::memory_order_release);
}

id<MTLTexture> make_texture(Display &display, MTLPixelFormat format, NSUInteger w, NSUInteger h) {
    MTLTextureDescriptor *descriptor = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:format width:std::max<NSUInteger>(1, w) height:std::max<NSUInteger>(1, h) mipmapped:NO];
    descriptor.usage = MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite;
    descriptor.storageMode = MTLStorageModePrivate;
    return [display.device newTextureWithDescriptor:descriptor];
}

void dispatch(Display &display, id<MTLComputeCommandEncoder> encoder, id<MTLComputePipelineState> kernel, std::array<id<MTLTexture>, 3> sampled,
    id<MTLTexture> into, Params params) {
    params.dst_size[0] = static_cast<int32_t>(into.width);
    params.dst_size[1] = static_cast<int32_t>(into.height);
    [encoder setComputePipelineState:kernel];
    for (NSUInteger i = 0; i < 3; i++) {
        // a binding the pass doesn't read still needs a picture
        [encoder setTexture:sampled[i] ? sampled[i] : sampled[0] atIndex:i];
        [encoder setSamplerState:display.linear atIndex:i];
    }
    [encoder setTexture:into atIndex:3];
    [encoder setBytes:&params length:sizeof(params) atIndex:0];
    [encoder dispatchThreadgroups:MTLSizeMake((into.width + 7) / 8, (into.height + 7) / 8, 1) threadsPerThreadgroup:MTLSizeMake(8, 8, 1)];
}

// Brightness at four sizes, and the motion since the picture before: found small, refined larger
bool analyse(Display &display, id<MTLCommandBuffer> commands, Picture &picture) {
    Analysis &own = display.analysis[picture.slot];
    const NSUInteger w = picture.texture.width, h = picture.texture.height;
    if (own.w != w || own.h != h) {
        own = {};
        for (int i = 0; i < LEVELS; i++) {
            const uint32_t lw = LEVEL_WIDTH[i], lh = std::max(1u, static_cast<uint32_t>(std::lround(static_cast<double>(lw) * h / w)));
            own.luma[i] = make_texture(display, MTLPixelFormatR16Float, lw, lh);
            own.field[i] = make_texture(display, MTLPixelFormatRGBA16Float, blocks(lw), blocks(lh));
            own.smooth[i] = make_texture(display, MTLPixelFormatRGBA16Float, blocks(lw), blocks(lh));
            if (!own.luma[i] || !own.field[i] || !own.smooth[i]) {
                own = {};
                return false;
            }
        }
        own.w = w;
        own.h = h;
    }
    id<MTLComputeCommandEncoder> encoder = [commands computeCommandEncoder];
    if (!encoder)
        return false;
    for (int i = 0; i < LEVELS; i++) {
        Params params{};
        params.p[0] = i ? 1.0f : 0.0f;
        dispatch(display, encoder, display.kernels.luma, { i ? own.luma[i - 1] : picture.texture, nil, nil }, own.luma[i], params);
    }
    const Picture *before = display.pictures.empty() ? nullptr : &display.pictures.back();
    if (before && display.analysis[before->slot].w == w && display.analysis[before->slot].h == h) {
        const Analysis &older = display.analysis[before->slot];
        for (int i = LEVELS - 1; i >= 0; i--) {
            const bool smallest = i == LEVELS - 1;
            Params params{};
            params.src_size[0] = static_cast<int32_t>(own.luma[i].width);
            params.src_size[1] = static_cast<int32_t>(own.luma[i].height);
            params.p[0] = smallest ? 8.0f : 2.0f; // how far to search
            params.p[1] = smallest ? 0.0f : 1.0f;
            params.p[2] = 0.0005f; // flat areas keep still
            dispatch(display, encoder, display.kernels.motion, { older.luma[i], own.luma[i], smallest ? own.luma[i] : own.smooth[i + 1] }, own.field[i], params);
            dispatch(display, encoder, display.kernels.smooth, { own.field[i], nil, nil }, own.smooth[i], Params{});
        }
        picture.motion_from = before->number;
    }
    [encoder endEncoding];
    return true;
}

id<MTLTexture> make_between(Display &display, id<MTLCommandBuffer> commands, const Picture &older, const Picture &newer, float phase) {
    const NSUInteger w = newer.texture.width, h = newer.texture.height;
    if (!display.chosen || display.chosen.width != w / 3 || display.chosen.height != h / 3)
        display.chosen = make_texture(display, MTLPixelFormatRGBA16Float, w / 3, h / 3);
    id<MTLTexture> __strong &into = display.between[display.between_index++ % display.between.size()];
    if (!into || into.width != w || into.height != h)
        into = make_texture(display, MTLPixelFormatRGBA8Unorm, w, h);
    id<MTLComputeCommandEncoder> encoder = display.chosen && into ? [commands computeCommandEncoder] : nil;
    if (!encoder)
        return nil;
    const Analysis &motion = display.analysis[newer.slot];
    // (the numbers were chosen against true in-between pictures: HANDOFF 2.24)
    Params params{};
    params.tex_size[0] = static_cast<int32_t>(motion.luma[0].width);
    params.tex_size[1] = static_cast<int32_t>(motion.luma[0].height);
    params.p[0] = phase;
    params.p[1] = 0.15f;
    params.p[2] = 0.5f;
    params.p[3] = 6.0f;
    dispatch(display, encoder, display.kernels.select, { older.texture, newer.texture, motion.smooth[0] }, display.chosen, params);
    params = {};
    params.p[0] = phase;
    params.p[1] = 0.2f;
    params.p[2] = 0.4f;
    params.p[3] = 0.6f;
    dispatch(display, encoder, display.kernels.blend, { older.texture, newer.texture, display.chosen }, into, params);
    [encoder endEncoding];
    return into;
}

// MetalFX only while it costs the game nothing: not on a hot phone, and not when the display's own work
// takes the GPU more than a quarter of a refresh. It tries again after a while.
bool room_for_metalfx(Display &display) {
    if (NSProcessInfo.processInfo.thermalState >= NSProcessInfoThermalStateSerious) {
        display.judged = 0;
        return false;
    }
    if (display.rest) {
        display.rest--;
        return false;
    }
    const uint64_t now = display.counters.gpu_total_us.load(std::memory_order_relaxed);
    // (what was done while MetalFX rested does not count)
    if (display.judged == 0)
        display.judged_gpu_us = now;
    if (++display.judged <= 60)
        return true;
    const double each_ms = (now - display.judged_gpu_us) / 1000.0 / 60;
    display.judged = 0;
    const double allowed_ms = display.refresh.load(std::memory_order_relaxed) * 1000.0 * 0.25;
    if (each_ms <= allowed_ms) {
        display.rest_length = std::max(300u, display.rest_length / 2);
        return true;
    }
    LOG_INFO("Switch display: {:.1f} ms of the GPU for each picture, MetalFX steps aside for {} pictures", each_ms, display.rest_length);
    display.rest = display.rest_length;
    display.rest_length = std::min(7200u, display.rest_length * 2);
    return false;
}

// Compiles the shaders for the in-between pictures. While the game loads: at the first picture it held up
// the first second of the game.
void prepare_kernels(const std::shared_ptr<Display> &display) {
    if (!display->options.generate || display->kernels_tried)
        return;
    display->kernels_tried = true;
    const auto kernel = [&](const char *name) { return make_frame_kernel(display->device, display->assets, name); };
    display->kernels = { kernel("fg_luma.comp.spv"), kernel("fg_motion.comp.spv"), kernel("fg_smooth.comp.spv"),
        kernel("fg_select.comp.spv"), kernel("fg_blend.comp.spv") };
    if (!display->kernels.ready())
        LOG_ERROR("Switch display: frame generation stays off");
}

// A picture of the game, finished by the GPU
void show_on_queue(const std::shared_ptr<Display> &display, int slot, id<MTLTexture> texture, double made_at) {
    display->waiting--;
    if (!display->may_present()) {
        display->making = false;
        display->clock.reset();
        return let_go(display, { slot });
    }
    prepare_kernels(display);
    Picture picture;
    picture.number = display->next_id++;
    picture.slot = slot;
    picture.texture = texture;
    // On a hot phone the game is slow, which is when this helps the most: it goes on, short of the point
    // where iOS dims the screen
    const bool making = display->kernels.ready() && NSProcessInfo.processInfo.thermalState < NSProcessInfoThermalStateCritical
        && display->clock.add(picture.number, made_at, CACurrentMediaTime(), display->refresh.load(std::memory_order_relaxed));
    if (making) {
        id<MTLCommandBuffer> commands = begin(display, 100);
        if (!commands) {
            display->counters.late++;
            return let_go(display, { slot });
        }
        analyse(*display, commands, picture);
        display->pictures.push_back(picture);
        std::vector<int> done;
        while (display->pictures.size() > PictureClock::KEEP) {
            done.push_back(display->pictures.front().slot);
            display->pictures.pop_front();
        }
        finish(display, commands, std::move(done));
        display->making.store(true, std::memory_order_release); // shown at the next refresh
        return;
    }
    display->making = false;
    // As fast as the display (or without frame generation): straight to the screen.
    // A newer picture is already here and another one behind it: this one would only add delay.
    if (display->waiting.load() >= 2) {
        display->counters.late++;
        return let_go(display, { slot });
    }
    id<MTLCommandBuffer> commands = begin(display, 250);
    if (!commands) {
        display->counters.late++;
        return let_go(display, { slot });
    }
    std::vector<int> done{ slot };
    for (const Picture &kept : display->pictures)
        done.push_back(kept.slot);
    display->pictures.clear();
    present(display, commands, texture, false);
    display->last_shown_id = picture.number;
    finish(display, commands, std::move(done));
}

// A refresh of the display while pictures are being made
void refresh_on_queue(const std::shared_ptr<Display> &display, double now) {
    display->tick_waiting.store(false, std::memory_order_release);
    if (!display->making.load(std::memory_order_acquire) || display->pictures.empty() || !display->may_present())
        return;
    const auto choice = display->clock.choose(now, display->refresh.load(std::memory_order_relaxed));
    const auto find = [&](uint64_t number) -> const Picture * {
        for (const Picture &picture : display->pictures) {
            if (picture.number == number)
                return &picture;
        }
        return nullptr;
    };
    const Picture *older = find(choice.older), *newer = find(choice.newer);
    if (!newer)
        newer = &display->pictures.back();
    const bool between = older && older != newer && newer->motion_from == older->number;
    const Picture *whole = !between && older && choice.phase < 0.5 ? older : newer;
    // nothing new: the last picture stays
    if (!between && whole->number == display->last_shown_id)
        return;
    id<MTLCommandBuffer> commands = begin(display, 2);
    if (!commands) {
        display->counters.late++;
        return;
    }
    id<MTLTexture> made = between ? make_between(*display, commands, *older, *newer, static_cast<float>(choice.phase)) : nil;
    present(display, commands, made ? made : whole->texture, made != nil);
    display->last_shown_id = made ? 0 : whole->number;
    finish(display, commands, {});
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

} // namespace renderer::metal::switch_display

// The display's refreshes, on a thread of their own: the main thread may be busy
@interface HinokiSwitchRefresh : NSObject {
@public
    std::weak_ptr<renderer::metal::switch_display::Display> display;
    unsigned target;
}
@end

@implementation HinokiSwitchRefresh
- (void)run {
    @autoreleasepool {
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(refresh:)];
        const float most = target ? target : 120;
        if (@available(iOS 15.0, *))
            link.preferredFrameRateRange = CAFrameRateRangeMake(std::min(60.0f, most), most, most);
        [link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSRunLoopCommonModes];
    }
    while (true) {
        @autoreleasepool {
            const auto owner = display.lock();
            if (!owner || owner->closed.load())
                break;
        }
        CFRunLoopRunInMode(kCFRunLoopDefaultMode, 0.25, false);
    }
}
- (void)refresh:(CADisplayLink *)link {
    using namespace renderer::metal::switch_display;
    const auto owner = display.lock();
    if (!owner || owner->closed.load()) {
        [link invalidate];
        return;
    }
    const double refresh = link.targetTimestamp - link.timestamp;
    if (refresh > 0.004 && refresh < 0.05)
        owner->refresh.store(refresh, std::memory_order_relaxed);
    if (!owner->making.load(std::memory_order_acquire) || owner->tick_waiting.exchange(true))
        return;
    const double now = link.timestamp;
    dispatch_async(owner->work, ^{
        @autoreleasepool {
            refresh_on_queue(owner, now);
        }
    });
}
@end

namespace renderer::metal::switch_display {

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
    if (display->options.generate) {
        const std::shared_ptr<Display> owner = display;
        dispatch_async(display->work, ^{
            @autoreleasepool {
                prepare_kernels(owner);
            }
        });
        HinokiSwitchRefresh *refresh = [HinokiSwitchRefresh new];
        refresh->display = display;
        refresh->target = options.target_hz;
        NSThread *thread = [[NSThread alloc] initWithTarget:refresh selector:@selector(run) object:nil];
        thread.name = @"Hinoki display refresh";
        thread.qualityOfService = NSQualityOfServiceUserInteractive;
        [thread start];
    }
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
    // the clock of the display's refreshes
    const double ago = std::chrono::duration<double>(std::chrono::steady_clock::now().time_since_epoch() - std::chrono::nanoseconds(time_ns)).count();
    const double made_at = CACurrentMediaTime() - std::clamp(ago, 0.0, 1.0);
    dispatch_async(display->work, ^{
        @autoreleasepool {
            show_on_queue(display, slot, picture, made_at);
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
    const unsigned shown = c.shown.exchange(0);
    return fmt::format("{} pictures from the game, {} shown ({} made), GPU {:.1f} ms each{}, longest gap {:.1f} ms, skipped: {} no slot, {} late, {} no screen",
        c.given.exchange(0), shown, c.made.exchange(0), c.gpu_us.exchange(0) / 1000.0 / std::max(1u, shown), display->rest ? " (MetalFX rests)" : "", c.longest_gap_us.exchange(0) / 1000.0, c.full.exchange(0),
        c.late.exchange(0), c.no_screen.exchange(0));
}

} // namespace renderer::metal::switch_display
