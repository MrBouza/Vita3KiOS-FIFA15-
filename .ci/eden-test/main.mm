// Opens, plays, pauses and closes a program in the Switch core again and again, the way the app does. Runs on
// a Mac: the same system calls, C++ library, processor type and MoltenVK as on an iPhone.
// Prints where every thread is when nothing moves for 25 seconds.
#import <AppKit/AppKit.h>
#import <Metal/Metal.h>
#import <QuartzCore/QuartzCore.h>
#include <unistd.h>
#include <atomic>
#include <chrono>
#include <condition_variable>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <deque>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <renderer/metal/switch_display.h>
namespace display = renderer::metal::switch_display;
#include "common/hinoki_stats.h"
#include "libretro_core/libretro.h"
#include "libretro_core/eden_libretro.h"
using namespace std::chrono_literals;
static std::atomic<bool> run{true}, can{true}, bridge{false};
static std::atomic<int> shown{0};
static std::atomic<bool> hidden{false};
extern "C" {
void HKTestLibrary(const char*);
void HKTestHome();
void HKPauseGuest(bool);
unsigned long long HKSourceFrames(void);
bool HKPoolMode() { return false; }
bool HKReady() { return true; }
size_t HKCacheSize() { return 32 << 20; }
bool HKTake(size_t, void**, void**) { return false; }
void HKLaunchFile(const char*) {}
void HKReturn(void*, void*, size_t) {}
bool HKCanPresent() { return can; }
bool HKCompact() { return false; }
bool HKFullCapture() { return true; }
bool HKHome60() { return false; }
bool HKUpscales() { return bridge && display::active(); }
bool HKEnabled() { return bridge && display::active(); }
void HKGiveUp() { printf("GIVE UP\n"); display::give_up(); }
void HKPictureSize(unsigned sw, unsigned sh, unsigned* w, unsigned* h) { display::picture_size(sw, sh, *w, *h); }
int HKTakeSlot() { return display::take(); }
void HKReturnSlot(int s) { display::give_back(s); }
void HKShow(int s, void* t, long long ns) { shown++; display::show(s, t, ns); }
bool HKStartLoan(void*, size_t) { return true; }
void HKFinishLoan() {}
bool HKFreshPages(void*, size_t) { return false; }
void HKClearLent(void* p, size_t n) { memset(p, 0, n); }
unsigned long long HKLoan() { return 0; }
unsigned long long HKLeft() { return 4ull << 30; }
unsigned long long HKFootprint() { return 1ull << 30; }
int HKPressure() { return 0; }
int HKHeat() { return 0; }
const char* HKReport(unsigned long long) { return "test"; }
const char* HKModFolder() { return ""; }
void HKArtwork(const char*, const void*, size_t) {}
void HKReleaseLibrary() {}
void HKProblem(const char* t) { printf("PROBLEM %s\n", t); }
bool HKInBackground() { return hidden; }
int HKSoundWanted(unsigned*) { return -1; }
unsigned HKSoundGaps() { return 0; }
void* vaGetDisplay(void*) { return nullptr; }
int vaMapBuffer2(void*, unsigned, void**, unsigned) { return -1; }
void HKRememberProgram(unsigned long long) {}
void HKVisitLibrary(void (*)(const char*)) {}
}
static std::atomic<long> steps{0};
static std::atomic<const char*> where{"start"};
static bool Env(unsigned cmd, void* data) {
    switch (cmd) {
    case RETRO_ENVIRONMENT_SHUTDOWN: printf("core asked to stop\n"); run = false; return true;
    case RETRO_ENVIRONMENT_SET_MESSAGE: printf("message: %s\n", static_cast<retro_message*>(data)->msg); return true;
    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME: return true;
    case RETRO_ENVIRONMENT_GET_VARIABLE: return false;
    default: return false;
    }
}
int main(int argc, char** argv) {
    setvbuf(stdout, nullptr, _IOLBF, 0);
    std::thread([] {
        long last = -1;
        for (int still = 0;;) {
            std::this_thread::sleep_for(1s);
            const long now = steps;
            still = now == last ? still + 1 : 0;
            last = now;
            if (still == 25) {
                printf("STUCK at: %s\n", where.load());
                fflush(stdout);
                system(("sample " + std::to_string(getpid()) + " 1 -mayDie -file /tmp/stuck.txt >/dev/null 2>&1; cat /tmp/stuck.txt").c_str());
                _exit(3);
            }
        }
    }).detach();
    [NSApplication sharedApplication];
    NSWindow* window = [[NSWindow alloc] initWithContentRect:NSMakeRect(0, 0, 1280, 720) styleMask:NSWindowStyleMaskTitled backing:NSBackingStoreBuffered defer:NO];
    CAMetalLayer* layer = [CAMetalLayer layer];
    layer.device = MTLCreateSystemDefaultDevice();
    layer.frame = CGRectMake(0, 0, 1280, 720);
    layer.contentsScale = 1;
    layer.drawableSize = CGSizeMake(1280, 720);
    window.contentView.layer = layer;
    window.contentView.wantsLayer = YES;
    [window orderFrontRegardless];
    printf("device: %s\n", layer.device.name.UTF8String ?: "none");
    const int rounds = argc > 2 ? atoi(argv[2]) : 3;
    const double seconds = argc > 3 ? atof(argv[3]) : 5;
    std::thread([=] {
    for (int r = 0; r < rounds; r++) {
        run = true; can = true; shown = 0; bridge = r % 2 == 1 && !getenv("HK_OWN");
        dispatch_sync(dispatch_get_main_queue(), ^{
            display::Options options;
            options.generate = true;
            options.upscale = r % 4 == 1;
            options.can_present = [] { return can.load(); };
            if (bridge && !display::open((__bridge void*)layer, options, getenv("HK_SHADERS"))) printf("display ERROR: did not open\n");
        });
        std::atomic<bool> done{false};
        std::thread resizer([&] { int n = 0; while (!done) { eden_libretro_resize(1280 + (n++ % 3), 720); std::this_thread::sleep_for(50ms); } });
        std::thread emu([&] {
            retro_set_environment(Env);
            retro_set_video_refresh([](const void*, unsigned, unsigned, size_t) {});
            retro_set_audio_sample([](int16_t, int16_t) {});
            retro_set_audio_sample_batch([](const int16_t*, size_t f) { return f; });
            retro_set_input_poll([] {});
            retro_set_input_state([](unsigned p, unsigned d, unsigned, unsigned id) -> int16_t { static unsigned r = 1; r = r * 1103515245u + 12345u; return p == 0 && d == 1 && (id >= 4 && id <= 7) ? (r >> 20) & 1 : 0; });
            eden_libretro_set_data_root(getenv("HK_DATA"));
            eden_libretro_set_metal_layer((__bridge void*)layer, 1280, 720);
            retro_init();
            retro_set_controller_port_device(0, RETRO_DEVICE_JOYPAD);
            retro_game_info info{}; info.path = argv[1];
            where = "loading"; steps++;
            const bool ok = retro_load_game(&info);
            where = "playing"; steps++;
            printf("round %d loaded %d\n", r, ok);
            if (!ok) { retro_deinit(); return; }
            if (r % 2 == 0) HKTestLibrary(argv[1]);
            if (r % 3 != 1) HKTestHome(); // what only the HOME Menu asks for
            const auto start = std::chrono::steady_clock::now();
            auto since = [&] { return std::chrono::duration<double>(std::chrono::steady_clock::now() - start).count(); };
            const double length = r % 3 == 2 ? 0.3 : seconds; // now and then closed while it still starts
            bool was_hidden = false;
            while (run && since() < length) {
                retro_run(); steps++;
                if (r % 4 == 3 && since() > 2 && !was_hidden) { was_hidden = true; hidden = true; for (int i = 0; i < 20; i++) retro_run(); std::this_thread::sleep_for(500ms); hidden = false; printf("back on screen\n"); }
                if (r % 5 == 4 && since() > 2) { Common::hk_failed = true; }
            }
            if (r % 8 == 3) hidden = true; // closed while hidden
            const auto frames = HKSourceFrames();
            can = false; HKPauseGuest(true);
            std::this_thread::sleep_for(300ms);
            if (r % 4 == 1) { can = true; HKPauseGuest(false); for (int i = 0; i < 20 && run; i++) retro_run(); }
            const auto t = std::chrono::steady_clock::now();
            printf("round %d: %llu frames, %d through the app's display; closing\n", r, frames, shown.load());
            where = "closing"; steps++;
            retro_unload_game();
            retro_deinit(); hidden = false; steps++;
            printf("round %d closed in %.0f ms\n", r, std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - t).count());
        });
        emu.join(); done = true; resizer.join();
        if (bridge) printf("round %d display: %s\n", r, display::report().c_str());
        dispatch_sync(dispatch_get_main_queue(), ^{ display::close(); });
    }
    printf("ALL DONE\n");
    fflush(stdout);
    _exit(0);
    }).detach();
    [NSApp run];
}
