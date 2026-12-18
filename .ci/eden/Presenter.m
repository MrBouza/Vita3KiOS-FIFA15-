// SPDX-License-Identifier: GPL-3.0-or-later
#import <UIKit/UIKit.h>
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
@property(nonatomic) double minimumInterval;
@property(nonatomic,strong) dispatch_semaphore_t capacity;
@end
@implementation HKEdenDisplay
@end

// Installed on the main thread before pthread_create. Released after join.
static HKEdenDisplay *display;

void HKLayout(CAMetalLayer *base) {
    if (display) display.layer.frame = AVMakeRectWithAspectRatioInsideRect(CGSizeMake(16,9), base.bounds);
}

void HKClear(void) {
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
    BOOL fg = [NSUserDefaults.standardUserDefaults boolForKey:@"eden_fg"];
    BOOL fx = [NSUserDefaults.standardUserDefaults boolForKey:@"eden_fx"];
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
        // Symmetric motion search per 8x8 block. Reject unreliable matches at cuts.
        NSString *source = @"#include <metal_stdlib>\nusing namespace metal;\n"
        "kernel void mid(texture2d<float> a [[texture(0)]], texture2d<float> b [[texture(1)]],"
        "texture2d<float, access::write> dst [[texture(2)]], uint2 p [[thread_position_in_grid]],"
        "uint i [[thread_index_in_threadgroup]]) {"
        "constexpr sampler s(coord::pixel, address::clamp_to_edge, filter::nearest);"
        "threadgroup float2 mv; threadgroup float score;"
        "if(i==0){ float2 c=float2(p)+4.5; score=100.; mv=0.;"
        "for(int y=-4;y<=4;y+=2)for(int x=-4;x<=4;x+=2){ float2 v=float2(x,y);"
        "float e=dot(v,v)*0.0004;"
        "for(int j=-2;j<=2;j+=4)for(int k=-2;k<=2;k+=4){float2 q=c+float2(j,k);"
        "float3 z=a.sample(s,q-v).rgb-b.sample(s,q+v).rgb; e+=dot(z,z);}"
        "if(e<score){score=e;mv=v;}}}"
        "threadgroup_barrier(mem_flags::mem_threadgroup);"
        "if(p.x>=960||p.y>=540)return; float2 q=float2(p)+0.5;"
        "dst.write(score>0.35 ? b.read(p) : mix(a.sample(s,q-mv),b.sample(s,q+mv),0.5f),p);}";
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
    d.minimumInterval = 1.35 / MAX(60, UIScreen.mainScreen.maximumFramesPerSecond);
    d.capacity = dispatch_semaphore_create(2);
    d.layer = [CAMetalLayer layer];
    d.layer.device = gpu;
    d.layer.pixelFormat = MTLPixelFormatBGRA8Unorm;
    d.layer.framebufferOnly = NO;
    d.layer.drawableSize = d.scaler ? CGSizeMake(1600,900) : CGSizeMake(960,540);
    display = d;
    HKLayout(base);
    [base addSublayer:d.layer];
}

bool HKEnabled(void) { return display != nil; }

static void Present(HKEdenDisplay *d, id<MTLCommandBuffer> cb, id<MTLTexture> src, double delay) {
    id<CAMetalDrawable> drawable = [d.layer nextDrawable];
    if (!drawable) return;
    if (d.scaler) {
        d.scaler.colorTexture = src;
        d.scaler.outputTexture = d.scaled;
        [d.scaler encodeToCommandBuffer:cb];
        src = d.scaled;
    }
    id<MTLBlitCommandEncoder> blit = [cb blitCommandEncoder];
    [blit copyFromTexture:src toTexture:drawable.texture];
    [blit endEncoding];
    if (delay > 0) [cb presentDrawable:drawable afterMinimumDuration:delay];
    else [cb presentDrawable:drawable];
}

void HKSubmit(const void *pixels) {
    @autoreleasepool {
        HKEdenDisplay *d = display;
        if (!d || dispatch_semaphore_wait(d.capacity, DISPATCH_TIME_NOW)) return;
        id<MTLTexture> next = d.uploads[d.nextUpload];
        id<MTLCommandBuffer> cb = [d.queue commandBuffer];
        if (!next || !cb) { dispatch_semaphore_signal(d.capacity); return; }
        d.nextUpload = (d.nextUpload + 1) % d.uploads.count;
        [next replaceRegion:MTLRegionMake2D(0,0,960,540) mipmapLevel:0 withBytes:pixels bytesPerRow:3840];
        double now = CACurrentMediaTime(), dt = now - d.last;
        BOOL generate = d.motion && d.previous && dt > d.minimumInterval && dt < 0.067;
        if (generate) {
            id<MTLComputeCommandEncoder> enc = [cb computeCommandEncoder];
            [enc setComputePipelineState:d.motion];
            [enc setTexture:d.previous atIndex:0];
            [enc setTexture:next atIndex:1];
            [enc setTexture:d.midpoint atIndex:2];
            [enc dispatchThreadgroups:MTLSizeMake(120,68,1) threadsPerThreadgroup:MTLSizeMake(8,8,1)];
            [enc endEncoding];
            Present(d,cb,d.midpoint,0);
            [cb commit];
            cb = [d.queue commandBuffer];
            if (!cb) { d.previous = nil; d.last = 0; dispatch_semaphore_signal(d.capacity); return; }
        }
        Present(d,cb,next,generate ? dt * 0.5 : 0);
        [cb addCompletedHandler:^(id<MTLCommandBuffer> done) { dispatch_semaphore_signal(d.capacity); }];
        [cb commit];
        if (d.motion) d.previous = next;
        d.last = now;
    }
}
