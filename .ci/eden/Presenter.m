// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
#import <stdatomic.h>
#import <Metal/Metal.h>
#import <MetalFX/MetalFX.h>
#import <QuartzCore/CAMetalLayer.h>
#import <AVFoundation/AVFoundation.h>

// The Vulkan bridge hands us completed BGRA frames. No aliases to a MoltenVK
// drawable, borrowed VkImage or mapped buffer survive a presentation call.
@interface HKEdenDisplay : NSObject
@property(nonatomic,strong) CAMetalLayer *layer;
@property(nonatomic,strong) id<MTLCommandQueue> queue;
@property(nonatomic,strong) id<MTLFXSpatialScaler> scaler;
@property(nonatomic,strong) id<MTLComputePipelineState> motion;
@property(nonatomic,strong) id<MTLTexture> previous, midpoint, scaled;
@property(nonatomic) double last;
@property(nonatomic,strong) NSArray<id<MTLTexture>> *uploads;
@property(nonatomic) NSUInteger nextUpload;
@property(nonatomic) double interval;
@property(nonatomic) double windowStart, lastShown, displayRate;
@property(nonatomic) unsigned frames;
@property(nonatomic) int target;
@property(nonatomic) BOOL second;
@property(nonatomic,strong) dispatch_semaphore_t capacity;
@property(nonatomic,strong) dispatch_queue_t presentation;
@property(atomic) BOOL retired;
@end
@implementation HKEdenDisplay
@end

// Installed on the main thread before pthread_create. Released after join.
static HKEdenDisplay *display;

// Only bypass new readbacks after a completed frame was already refused.
// The capacity semaphore stays authoritative. Never reserve a slot here.
static atomic_bool congested;
bool HKDisplayBusy(void) {
    if (!atomic_load_explicit(&congested, memory_order_relaxed)) return false;
    HKEdenDisplay *d = display;
    if (!d) return false;
    if (dispatch_semaphore_wait(d.capacity, DISPATCH_TIME_NOW)) return true;
    dispatch_semaphore_signal(d.capacity);
    atomic_store_explicit(&congested, false, memory_order_relaxed);
    return false;
}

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
        "threadgroup float cost[25]; threadgroup float2 mv; threadgroup float score;"
        "if(i<25){ float2 c=float2(g)*8.0f+4.5f; float2 v=(float2(i%5,i/5)-2.0f)*2.0f;"
        "float e=dot(v,v)*0.0004f;"
        "for(int j=-2;j<=2;j+=4)for(int k=-2;k<=2;k+=4){float2 q=c+float2(j,k);"
        "float3 z=a.sample(s,q-v).rgb-b.sample(s,q+v).rgb; e+=dot(z,z);}cost[i]=e;}"
        "threadgroup_barrier(mem_flags::mem_threadgroup);"
        "if(i==0){score=cost[12];mv=float2(0);"
        "for(uint n=0;n<25;n++)if(cost[n]<score){score=cost[n];mv=(float2(n%5,n/5)-2.0f)*4.0f;}}"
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
    // Two in flight plus the previous frame retained for motion analysis.
    NSMutableArray *uploads = [NSMutableArray array];
    for (NSUInteger i = 0; i < (d.motion ? 3 : 2); ++i) {
        id<MTLTexture> t = MakeTexture(gpu,960,540,MTLTextureUsageShaderRead | d.scaler.colorTextureUsage,YES);
        if (!t) return;
        [uploads addObject:t];
    }
    d.uploads = uploads;
    d.target = [HKOption(@"eden_target") integerValue] == 90 && UIScreen.mainScreen.maximumFramesPerSecond >= 90 ? 90 : 60;
    d.capacity = dispatch_semaphore_create(2);
    d.presentation = dispatch_queue_create("org.vita3k.ios.switch.present",
        dispatch_queue_attr_make_with_qos_class(DISPATCH_QUEUE_SERIAL, QOS_CLASS_USER_INTERACTIVE, 0));
    d.layer = [CAMetalLayer layer];
    d.layer.device = gpu;
    d.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    d.layer.framebufferOnly = NO;
    d.layer.drawableSize = d.scaler ? CGSizeMake(1600,900) : CGSizeMake(960,540);
    atomic_store(&congested, false);
    display = d;
    HKLayout(base);
    [base addSublayer:d.layer];
}

bool HKEnabled(void) { return display != nil; }

double HKDisplayRate(void) {
    HKEdenDisplay *d = display;
    if (!d) return 0;
    @synchronized(d) {
        return CACurrentMediaTime() - d.lastShown < 1.0 ? d.displayRate : 0;
    }
}

static BOOL Present(HKEdenDisplay *d, id<MTLCommandBuffer> cb, id<MTLTexture> src, double delay) {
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
    if (delay > 0) [cb presentDrawable:drawable afterMinimumDuration:delay];
    else [cb presentDrawable:drawable];
    return YES;
}

void HKSubmit(const void *pixels) {
    @autoreleasepool {
        HKEdenDisplay *d = display;
        if (!d || d.retired || !HKCanPresent()) return;
        if (dispatch_semaphore_wait(d.capacity, DISPATCH_TIME_NOW)) {
            atomic_store_explicit(&congested, true, memory_order_relaxed);
            return;
        }
        atomic_store_explicit(&congested, false, memory_order_relaxed);
        id<MTLTexture> next = d.uploads[d.nextUpload];
        id<MTLCommandBuffer> first = [d.queue commandBuffer];
        if (!next || !first) { dispatch_semaphore_signal(d.capacity); return; }
        d.nextUpload = (d.nextUpload + 1) % d.uploads.count;
        [next replaceRegion:MTLRegionMake2D(0,0,960,540) mipmapLevel:0 withBytes:pixels bytesPerRow:3840];
        // The caller owns mapped Vulkan memory only until we return. Copy
        // first, then release its readback slot before waiting on a drawable.
        // Two outstanding submissions, plus one history texture when needed.
        const double now = CACurrentMediaTime();
        dispatch_async(d.presentation, ^{
            @autoreleasepool {
                id<MTLCommandBuffer> cb = first;
                if (d.retired || !HKCanPresent()) {
                    d.previous = nil;
                    d.last = d.interval = 0;
                    d.second = NO;
                    // Preserve FIFO completion order for the upload ring.
                    [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(d.capacity); }];
                    [cb commit];
                    return;
                }
                double dt = now - d.last;
                BOOL valid = dt > 0.006 && dt < 0.050;
                d.interval = valid ? (d.interval ? 0.85*d.interval + 0.15*dt : dt) : 0;
                // Three equally spaced output samples per two 60 Hz input intervals:
                // 2/3, 1+1/3, 2. Do not alternate a short interval with a long one.
                BOOL high = d.target == 90 && d.interval >= 0.014 && d.interval <= 0.0195;
                BOOL doubleRate = d.interval >= 0.027 && d.interval <= 0.040;
                BOOL generate = d.motion && d.previous && valid && (high || doubleRate) &&
                    NSProcessInfo.processInfo.thermalState < NSProcessInfoThermalStateSerious &&
                    !NSProcessInfo.processInfo.lowPowerModeEnabled;
                BOOL omitEndpoint = NO;
                double delay = 0;
                if (generate) {
                    id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
                    if (enc) {
                        omitEndpoint = high && !d.second;
                        float phase = high ? (d.second ? 1.0f/3 : 2.0f/3) : 0.5f;
                        delay = high ? 1.0/90 : 1.0/60;
                        [enc setComputePipelineState:d.motion];
                        [enc setBytes:&phase length:sizeof(phase) atIndex:0];
                        [enc setTexture:d.previous atIndex:0];
                        [enc setTexture:next atIndex:1];
                        [enc setTexture:d.midpoint atIndex:2];
                        [enc dispatchThreadgroups:MTLSizeMake(120,68,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
                        [enc endEncoding];
                        if (!Present(d,cb,d.midpoint,delay)) {
                            omitEndpoint = NO;
                            delay = 0;
                        } else if (!omitEndpoint) {
                            id<MTLCommandBuffer> endpoint = [d.queue commandBuffer];
                            if (endpoint) {
                                [cb commit];
                                cb = endpoint;
                            } else {
                                omitEndpoint = YES;
                            }
                        }
                    }
                }
                d.second = high && omitEndpoint;
                if (!omitEndpoint) Present(d,cb,next,delay);
                [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(d.capacity); }];
                [cb commit];
                if (d.motion) d.previous = next;
                d.last = now;
            }
        });
    }
}
