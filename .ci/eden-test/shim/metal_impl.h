// The few things switch_display.mm needs of the app, for the test on a Mac
#pragma once
// (as in metal_prelude.h: Apple's Ptr is out of the way)
#define __ASSERT_MACROS_DEFINE_VERSIONS_WITHOUT_UNDERSCORES 0
#define Ptr MacTypes_Ptr
#import <AppKit/AppKit.h>
#import <QuartzCore/CAFrameRateRange.h>
#import <QuartzCore/QuartzCore.h>
#undef Ptr
#include "metal_prelude.h"
#include "msl_translate.h"
#include <array>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <fstream>
#include <iterator>
#include <memory>
#include <mutex>
#include <string>
#include <util/log.h>
namespace fs = std::filesystem;
namespace renderer::metal {
inline id<MTLComputePipelineState> make_frame_kernel(id<MTLDevice> device, const fs::path &assets, const char *name) {
    std::ifstream file(assets / name, std::ios::binary);
    std::vector<char> bytes((std::istreambuf_iterator<char>(file)), std::istreambuf_iterator<char>());
    std::vector<uint32_t> words(bytes.size() / 4);
    memcpy(words.data(), bytes.data(), words.size() * 4);
    const MslShader msl = translate_compute_to_msl(words);
    NSError *error = nil;
    id<MTLLibrary> library = [device newLibraryWithSource:@(msl.source.c_str()) options:nil error:&error];
    id<MTLFunction> function = [library newFunctionWithName:@(msl.entry.c_str())];
    id<MTLComputePipelineState> pipeline = function ? [device newComputePipelineStateWithFunction:function error:&error] : nil;
    if (!pipeline)
        LOG_ERROR("{}: {} {}", name, msl.error, error ? error.localizedDescription.UTF8String : "");
    return pipeline;
}
} // namespace renderer::metal
// A Mac gives display links only to views: 60 times a second is close enough
@interface HKTestLink : NSObject
@property CAFrameRateRange preferredFrameRateRange;
@property CFTimeInterval timestamp, targetTimestamp;
@property (strong) id target;
@property SEL selector;
@property (strong) NSTimer *timer;
- (void)addToRunLoop:(NSRunLoop *)loop forMode:(NSRunLoopMode)mode;
- (void)invalidate;
@end
