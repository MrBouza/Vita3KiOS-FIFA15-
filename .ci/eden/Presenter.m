// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <AVFoundation/AVFoundation.h>
#import "Pacing.h"

// The Vulkan bridge hands us completed BGRA frames. No aliases to a MoltenVK
// drawable, borrowed VkImage or mapped buffer survive a presentation call.
// A thread of its own shows them, once per refresh of the display (Pacing.h
// says which): never more than one drawable at a time, a late frame doesn't
// push the next ones back, and the newest frame is never the one thrown away.
enum { HKSlots = 8 };
@interface HKEdenDisplay : NSObject {
@public
    HKHistory history;      // both under @synchronized(self)
    int uses[HKSlots];      // command buffers that still read a slot, plus one while it is written
}
@property(nonatomic,strong) CAMetalLayer *layer;
@property(nonatomic,strong) id<MTLCommandQueue> queue;
@property(nonatomic,strong) id<MTLFXSpatialScaler> scaler;
@property(nonatomic,strong) id<MTLComputePipelineState> motion;
@property(nonatomic,strong) id<MTLTexture> midpoint, scaled;
@property(nonatomic,strong) NSArray<id<MTLTexture>> *uploads;
@property(nonatomic) double windowStart, lastShown, displayRate;
@property(nonatomic) unsigned frames;
@property(nonatomic) int target;
@property(nonatomic,strong) dispatch_semaphore_t capacity;
@property(atomic) BOOL retired;
- (void)tick:(CADisplayLink *)link;
@end

// Installed on the main thread before pthread_create. Released after join.
static HKEdenDisplay *display;

// Every frame is taken: there is nothing for the core to skip.
bool HKDisplayBusy(void) { return false; }

void HKLayout(CAMetalLayer *base) {
    if (display) display.layer.frame = AVMakeRectWithAspectRatioInsideRect(CGSizeMake(16,9), base.bounds);
}

void HKClear(void) {
    display.retired = YES;
    [display.layer removeFromSuperlayer];
    display = nil;
}

static id<MTLTexture> MakeTexture(id<MTLDevice> gpu, NSUInteger w, NSUInteger h, MTLTextureUsage usage, BOOL shared) {
    MTLTextureDescriptor *desc = [MTLTextureDescriptor texture2DDescriptorWithPixelFormat:MTLPixelFormatBGRA8Unorm width:w height:h mipmapped:NO];
    desc.usage = usage;
    desc.storageMode = shared ? MTLStorageModeShared : MTLStorageModePrivate;
    return [gpu newTextureWithDescriptor:desc];
}

void HKPrepare(void *ptr) {
    CAMetalLayer *base = (__bridge CAMetalLayer *)ptr;
    HKClear();
    extern id HKOption(NSString *);
    BOOL fg = [HKOption(@"eden_fg") boolValue];
    BOOL fx = [HKOption(@"eden_fx") boolValue];
    if (!fg && !fx) return;
    id<MTLDevice> gpu = MTLCreateSystemDefaultDevice();
    HKEdenDisplay *d = [HKEdenDisplay new];
    d.queue = [gpu newCommandQueue];
    if (!d.queue) return;
    if (fx && [MTLFXSpatialScalerDescriptor supportsDevice:gpu]) {
        MTLFXSpatialScalerDescriptor *desc = [MTLFXSpatialScalerDescriptor new];
        desc.inputWidth = 960;
        desc.inputHeight = 540;
        desc.outputWidth = 1600;
        desc.outputHeight = 900;
        desc.colorTextureFormat = desc.outputTextureFormat = MTLPixelFormatBGRA8Unorm;
        desc.colorProcessingMode = MTLFXSpatialScalerColorProcessingModePerceptual;
        d.scaler = [desc newSpatialScalerWithDevice:gpu];
        if (d.scaler) {
            d.scaled = MakeTexture(gpu,1600,900,d.scaler.outputTextureUsage | MTLTextureUsageShaderRead,NO);
            if (!d.scaled) d.scaler = nil;
        }
    }
    if (fg) {
        // One candidate per lane. Each group estimates one motion vector.
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void mid(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]],"
        "texture2d<float, access::write> dst [[texture(2)]], constant float& phase [[buffer(0)]],"
        "uint2 p [[thread_position_in_grid]], uint i [[thread_index_in_threadgroup]], uint2 g [[threadgroup_position_in_grid]]) {"
        "constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);"
        "constexpr sampler l(coord::pixel, address::clamp_to_edge, filter::linear);"
        "const float o[7]={-10.0f,-5.0f,-2.0f,0.0f,2.0f,5.0f,10.0f};"
        "threadgroup float cost[49]; threadgroup float2 mv; threadgroup float score;"
        "if(i<49){ float2 c=float2(g)*8.0f+4.5f; float2 v=float2(o[i%7],o[i/7]);"
        "float e=dot(v,v)*0.0004f;"
        "for(int j=-2;j<=2;j+=4)for(int k=-2;k<=2;k+=4){float2 q=c+float2(j,k);"
        "float3 z=a.sample(s,q-v).rgb-b.sample(s,q+v).rgb; e+=dot(z,z);}cost[i]=e;}"
        "threadgroup_barrier(mem_flags::mem_threadgroup);"
        "if(i==0){score=cost[24];mv=float2(0);"
        "for(uint n=0;n<49;n++)if(cost[n]<score){score=cost[n];mv=float2(o[n%7],o[n/7])*2.0f;}}"
        "threadgroup_barrier(mem_flags::mem_threadgroup);"
        "if(p.x>=dst.get_width()||p.y>=dst.get_height())return; float2 q=float2(p)+0.5f;"
        "if(score>0.35f){dst.write(phase<0.5f?a.read(p):b.read(p),p);return;}"
        "dst.write(mix(a.sample(l,q-mv*phase),b.sample(l,q+mv*(1.0f-phase)),phase),p);}";
        NSError *error = nil;
        id<MTLLibrary> lib = [gpu newLibraryWithSource:source options:nil error:&error];
        id<MTLFunction> fn = [lib newFunctionWithName:@"mid"];
        if (fn) d.motion = [gpu newComputePipelineStateWithFunction:fn error:&error];
        if (error) NSLog(@"Eden interpolation: %@", error);
        d.midpoint = MakeTexture(gpu,960,540,MTLTextureUsageShaderRead | MTLTextureUsageShaderWrite | d.scaler.colorTextureUsage,NO);
        if (!d.midpoint) d.motion = nil;
    }
    if (!d.motion && !d.scaler) return;
    // Three frames kept, two command buffers in flight that read up to two each, one being written.
    NSMutableArray *uploads = [NSMutableArray array];
    for (NSUInteger i = 0; i < HKSlots; ++i) {
        id<MTLTexture> t = MakeTexture(gpu,960,540,MTLTextureUsageShaderRead | d.scaler.colorTextureUsage,YES);
        if (!t) return;
        [uploads addObject:t];
    }
    d.uploads = uploads;
    d.target = [HKOption(@"eden_target") integerValue] == 90 && UIScreen.mainScreen.maximumFramesPerSecond >= 90 ? 90 : 60;
    d.capacity = dispatch_semaphore_create(2);
    HKHistoryReset(&d->history);
    d.layer = [CAMetalLayer layer];
    d.layer.device = gpu;
    d.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    d.layer.framebufferOnly = NO;
    d.layer.drawableSize = d.scaler ? CGSizeMake(1600,900) : CGSizeMake(960,540);
    display = d;
    HKLayout(base);
    [base addSublayer:d.layer];
    NSThread *thread = [[NSThread alloc] initWithBlock:^{
        CADisplayLink *link = [CADisplayLink displayLinkWithTarget:d selector:@selector(tick:)];
        link.preferredFrameRateRange = d.target > 60 ? CAFrameRateRangeMake(60, 120, d.target) : CAFrameRateRangeMake(40, 60, 60);
        [link addToRunLoop:NSRunLoop.currentRunLoop forMode:NSDefaultRunLoopMode];
        while (!d.retired) @autoreleasepool {
            [NSRunLoop.currentRunLoop runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.25]];
        }
        [link invalidate];
    }];
    thread.name = @"Hinoki Switch display";
    thread.qualityOfService = NSQualityOfServiceUserInteractive;
    [thread start];
}

bool HKEnabled(void) { return display != nil; }

double HKDisplayRate(void) {
    HKEdenDisplay *d = display;
    if (!d) return 0;
    @synchronized(d) {
        return CACurrentMediaTime() - d.lastShown < 1.0 ? d.displayRate : 0;
    }
}

static BOOL Present(HKEdenDisplay *d, id<MTLCommandBuffer> cb, id<MTLTexture> src) {
    if (d.retired || !HKCanPresent()) return NO;
    id<CAMetalDrawable> drawable = [d.layer nextDrawable];
    if (!drawable) return NO;
    if (d.scaler) {
        d.scaler.colorTexture = src;
        d.scaler.outputTexture = d.scaled;
        [d.scaler encodeToCommandBuffer:cb];
        src = d.scaled;
    }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    if (!blit) return NO;
    [blit copyFromTexture:src toTexture:drawable.texture];
    [blit endEncoding];
    [drawable addPresentedHandler:^(id<MTLDrawable> shown) {
        double t = shown.presentedTime;
        @synchronized(d) {
            if (t <= d.lastShown) return;
            if (!d.windowStart || t - d.lastShown > 1.0) {
                d.windowStart = t;
                d.frames = 0;
                d.displayRate = 0;
            } else {
                d.frames += 1;
                if (t - d.windowStart >= 0.5) {
                    d.displayRate = d.frames / (t - d.windowStart);
                    d.frames = 0;
                    d.windowStart = t;
                }
            }
            d.lastShown = t;
        }
    }];
    [cb presentDrawable:drawable];
    return YES;
}

static bool Kept(const HKHistory *h, int slot) {
    for (int i = 0; i < h->count; ++i) if (h->slot[i] == slot) return true;
    return false;
}

void HKSubmit(const void *pixels) {
    @autoreleasepool {
        HKEdenDisplay *d = display;
        if (!d || d.retired || !HKCanPresent()) return;
        const double now = CACurrentMediaTime();
        int slot = -1;
        @synchronized(d) {
            for (int i = 0; i < HKSlots && slot < 0; ++i)
                if (!d->uses[i] && !Kept(&d->history, i)) slot = i;
            if (slot < 0) return; // the GPU is several frames behind
            d->uses[slot] = 1;
        }
        // The caller owns mapped Vulkan memory only until we return.
        [d.uploads[slot] replaceRegion:MTLRegionMake2D(0,0,960,540) mipmapLevel:0 withBytes:pixels bytesPerRow:3840];
        @synchronized(d) {
            d->uses[slot] = 0;
            HKHistoryAdd(&d->history, now, slot);
        }
    }
}

@implementation HKEdenDisplay
- (void)tick:(CADisplayLink *)link {
    if (self.retired || !HKCanPresent()) {
        @synchronized(self) { HKHistoryReset(&history); }
        return;
    }
    if (dispatch_semaphore_wait(self.capacity, DISPATCH_TIME_NOW)) return; // the GPU is behind
    NSProcessInfo *process = NSProcessInfo.processInfo;
    const bool canMix = self.motion && process.thermalState < NSProcessInfoThermalStateSerious && !process.lowPowerModeEnabled;
    const double period = link.targetTimestamp - link.timestamp;
    HKChoice choice;
    @synchronized(self) {
        choice = HKChoose(&history, link.timestamp, period > 0.004 ? period : 1.0 / 60, canMix);
        if (choice.kind != HKNothing) {
            uses[choice.a]++;
            uses[choice.b]++;
        }
    }
    id<MTLCommandBuffer> cb = choice.kind != HKNothing ? [self.queue commandBuffer] : nil;
    if (!cb) {
        @synchronized(self) {
            if (choice.kind != HKNothing) {
                uses[choice.a]--;
                uses[choice.b]--;
            }
        }
        dispatch_semaphore_signal(self.capacity);
        return;
    }
    id<MTLTexture> picture = self.uploads[choice.a];
    if (choice.kind == HKMade) {
        id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
        if (enc) {
            [enc setComputePipelineState:self.motion];
            [enc setBytes:&choice.phase length:sizeof(choice.phase) atIndex:0];
            [enc setTexture:self.uploads[choice.a] atIndex:0];
            [enc setTexture:self.uploads[choice.b] atIndex:1];
            [enc setTexture:self.midpoint atIndex:2];
            [enc dispatchThreadgroups:MTLSizeMake(120,68,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [enc endEncoding];
            picture = self.midpoint;
        }
    }
    // Without a drawable this refresh keeps the last picture; the frame is offered again
    if (!Present(self, cb, picture)) @synchronized(self) { history.shownSlot = -1; }
    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) {
        @synchronized(self) {
            self->uses[choice.a]--;
            self->uses[choice.b]--;
        }
        dispatch_semaphore_signal(self.capacity);
    }];
    [cb commit];
}
@end
