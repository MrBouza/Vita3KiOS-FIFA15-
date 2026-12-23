#!/usr/bin/env bash
# Builds the Switch core for this Mac, as patched for the app, and opens and closes a homebrew program with it.
set -euo pipefail
here="$(cd "$(dirname "$0")" && pwd)"
work="${RUNNER_TEMP:-/tmp}/core"
mkdir -p "$work" && cd "$work"
if [ ! -d .git ]; then
    git init -q
    git fetch -q --depth=1 https://github.com/kiddreads/eden-ios.git 753260d400aeb1e79fc62aed98171343ebef5791
    git checkout -q --detach FETCH_HEAD
fi
python3 "$here/../eden/adapt.py"
python3 - <<'P'
from pathlib import Path
def edit(path, a, b, count=1):
    p = Path(path); s = p.read_text()
    assert s.count(a) >= 1, (path, a)
    p.write_text(s.replace(a, b))
# The parts of the iOS build that matter here: its memory, no SDL, no keys needed for homebrew
edit("src/input_common/CMakeLists.txt", "if (NOT IOS)", "if (FALSE)")
edit("src/audio_core/CMakeLists.txt", "if (NOT IOS)", "if (FALSE)")
edit("src/common/host_memory.cpp", "#if defined(__APPLE__) && defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE", "#if 1")
edit("src/libretro_core/retro_core.cpp", "    if (!LibretroCore::Content::KeysPresent()) {", '    if (!LibretroCore::Content::KeysPresent() && !std::getenv("HK_TEST")) {')
edit("src/libretro_core/retro_core.cpp", "RETRO_API void retro_deinit() {\n", '''extern "C" void HKTestLibrary(const char* path) {
    hk_loading_game = true;
    HKAttachControl(*g_system, 0x0100152000022000ull, g_system->GetFilesystem()->OpenFile(std::string_view(path), FileSys::OpenMode::Read));
    hk_loading_game = false;
    printf("library attached: %d\\n", hk_library != nullptr);
}
extern "C" void HKTestHome() { g_system->GetGeneralChannelEvent().Signal(g_system->Kernel()); }
RETRO_API void retro_deinit() {
''')
# (as it was, to show that the test finds it)
edit("src/core/core.cpp", "            general_channel_event.reset();\n", '            if (!std::getenv("HK_OLD_HOME")) general_channel_event.reset();\n')
edit("src/core/core.cpp", "            general_channel_context.reset();\n", '            if (!std::getenv("HK_OLD_HOME")) general_channel_context.reset();\n')
edit("src/core/core.cpp", "#include <chrono>\n", "#include <chrono>\n#include <cstdlib>\n")
# Switches, to find out which change is to blame
edit("src/common/hk_wait.h", "        const std::uint32_t limit = hk_look_ns.load(std::memory_order_relaxed);", '        static const bool off = std::getenv("HK_NO_LOOK") != nullptr;\n        const std::uint32_t limit = off ? 0 : hk_look_ns.load(std::memory_order_relaxed);')
edit("src/common/hk_wait.h", "#include <cstdint>\n", "#include <cstdint>\n#include <cstdlib>\n")
edit("src/hid_core/hid_core.cpp", "        while (setting_up.test_and_set(std::memory_order_acquire)) {", '        while (!std::getenv("HK_NO_LOCK") && setting_up.test_and_set(std::memory_order_acquire)) {')
edit("src/hid_core/hid_core.cpp", "#include <atomic>\n", "#include <atomic>\n#include <cstdlib>\n")
# A game that frees the memory of all its images again and again while it draws (HK_FREE), and how that was
# done before (HK_OLD_FREE)
edit("src/video_core/texture_cache/texture_cache.h", "        if (!Common::hk_graphics_thread) {\n", '        if (!Common::hk_graphics_thread && !std::getenv("HK_OLD_FREE")) {\n')
edit("src/video_core/texture_cache/texture_cache.h", "template <class P>\nvoid TextureCache<P>::UnmapMemory(", """template <class P>
size_t TextureCache<P>::HKTestFree() {
    boost::container::small_vector<std::pair<DAddr, size_t>, 16> memory;
    for (auto [id, image] : slot_images) {
        if (True(image->flags & ImageFlagBits::Registered)) memory.emplace_back(image->cpu_addr, image->guest_size_bytes);
    }
    for (const auto& [addr, size] : memory) UnmapMemory(addr, size);
    return memory.size();
}

template <class P>
void TextureCache<P>::UnmapMemory(""")
edit("src/video_core/texture_cache/texture_cache_base.h", "    void UnmapMemory(DAddr cpu_addr, size_t size);", "    void UnmapMemory(DAddr cpu_addr, size_t size);\n    size_t HKTestFree();")
# An error on the fence thread in the middle of a game (HK_THROW)
edit("src/video_core/fence_manager.h", """                Common::HKGuard("Waiting for the GPU", [&] {
""", """                Common::HKGuard("Waiting for the GPU", [&] {
                    static const bool broken = std::getenv("HK_THROW") != nullptr;
                    static std::atomic<int> count{0};
                    if (broken && ++count % 60 == 0) throw std::runtime_error("a test");
""")
edit("src/video_core/fence_manager.h", "#include <algorithm>\n", "#include <algorithm>\n#include <atomic>\n#include <cstdlib>\n#include <stdexcept>\n")
edit("src/video_core/renderer_vulkan/vk_rasterizer.h", "    void HKBeforeCommands() override;\n", """    void HKBeforeCommands() override;
    void HKTestFree() {
        std::scoped_lock lock{texture_cache.mutex};
        texture_cache.HKTestFree();
    }
""")
edit("src/video_core/renderer_vulkan/renderer_vulkan.cpp", "RendererVulkan::~RendererVulkan() {\n", "RendererVulkan::~RendererVulkan() {\n    hk_test_free = {};\n")
edit("src/video_core/renderer_vulkan/renderer_vulkan.h", "    Frame applet_frame{};\n", "    std::jthread hk_test_free;\n    Frame applet_frame{};\n")
edit("src/video_core/renderer_vulkan/renderer_vulkan.h", "#include <chrono>\n", "#include <chrono>\n#include <thread>\n")
edit("src/video_core/renderer_vulkan/renderer_vulkan.cpp", "    if (!render_window.IsShown() || !HKCanPresent()) return;\n", """    if (!render_window.IsShown() || !HKCanPresent()) return;
    if (std::getenv("HK_FREE") && !hk_test_free.joinable()) {
        hk_test_free = std::jthread([this](std::stop_token stop) {
            while (!stop.stop_requested()) {
                rasterizer.HKTestFree();
                std::this_thread::sleep_for(std::chrono::milliseconds(2));
            }
        });
    }
""")
P
brew list brotli >/dev/null 2>&1 || brew install brotli >/dev/null
for tool in ninja ccache glslang; do command -v "$tool" >/dev/null || brew install "$tool" >/dev/null; done
cmake -B b -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0 \
  -DCMAKE_C_FLAGS="-mcpu=apple-a12 -g1" -DCMAKE_CXX_FLAGS="-mcpu=apple-a12 -g1" \
  -DENABLE_QT=OFF -DENABLE_QT_TRANSLATION=OFF -DYUZU_CMD=OFF -DYUZU_ROOM=OFF -DYUZU_ROOM_STANDALONE=OFF \
  -DENABLE_CUBEB=OFF -DENABLE_LIBUSB=OFF -DENABLE_WEB_SERVICE=OFF -DENABLE_UPDATE_CHECKER=OFF -DUSE_DISCORD_PRESENCE=OFF \
  -DENABLE_WIFI_SCAN=OFF -DYUZU_TESTS=OFF -DBUILD_TESTING=OFF -DENABLE_LIBRETRO=ON -DUSE_CCACHE=ON -DYUZU_DISABLE_LLVM=ON \
  -DYUZU_USE_BUNDLED_FFMPEG=ON -DYUZU_USE_BUNDLED_SIRIT=ON -DYUZU_DOWNLOAD_TIME_ZONE_DATA=ON -DENABLE_OPENGL=OFF \
  -DYUZU_USE_CPM=ON > configure.log 2>&1 || { tail -40 configure.log; exit 1; }
moltenvk() {
if ! curl -fLsS -o mvk.tar https://github.com/V380-Ori/Ryujinx.MoltenVK/releases/download/v1.4.1-ryujinx/MoltenVK-macos.tar; then
    brew install molten-vk >/dev/null; cp "$(brew --prefix molten-vk)/lib/libMoltenVK.dylib" .
else
    tar xf mvk.tar; cp "$(find . -name libMoltenVK.dylib -not -path './.cache/*' | head -1)" ./libMoltenVK.dylib || true
fi
}
export MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION=1
if [ -n "${HK_SPEED:-}" ]; then
    moltenvk; headers="$(ls -d .cache/cpm/vulkanheaders/*/include | head -1)"
    VULKAN_HEADERS="$headers" bash "$here/shaders.sh" 48
    # How fast it is beside Dynarmic
    cmake --build b --target dynarmic > build.log 2>&1 || { tail -40 build.log; exit 1; }
    boost="$(for d in .cache/cpm/boost/*/libs/*/include; do echo "-I$d"; done)"
    dynarmic="$(find b -name 'libdynarmic.a' -o -name 'libmcl.a') -L/opt/homebrew/lib -lfmt -Wl,-dead_strip -Wl,-undefined,dynamic_lookup"
    # The one of 32-bit games
    xcrun clang++ -std=c++20 -O2 -Isrc -Isrc/dynarmic/src -I/opt/homebrew/include $boost "$here/arm32_programs.cpp" $dynarmic -o arm32 && ./arm32 5 && ACCURATE=1 ./arm32 1 && ./arm32 random 20000 7 | tee random.txt
    ./arm32 making 400 && ./arm32 making 1500 & sleep 1; sample arm32 3 1 -mayDie -file sample.txt >/dev/null 2>&1 || true; wait; sed -n '/Sort by top of stack/,/Binary Images/p' sample.txt | head -45
    grep -q 5f3d253fd37a4dc9 random.txt # (what the same version gives under qemu)
    xcrun clang++ -std=c++20 -O2 -mcpu=cortex-a57 -DHK_DYNARMIC -Isrc/dynarmic/src $boost "$here/direct_programs.cpp" "$here/../eden/direct_jit.cpp" $dynarmic -o bench
    ./bench 40
    exit 0
fi
cmake --build b --target eden_libretro -- -k 0 > build.log 2>&1 || { grep -E "error:|FAILED|ld: |Undefined" build.log | head -60; tail -5 build.log; exit 1; }
tail -1 build.log
find b .cache -name '*.a' | grep -v "ios\|openssl-build/\(apps\|providers\)\|MoltenVK\|xcframework\|libtemplate" > libs.txt
# The app's own display: frame generation and MetalFX
root="$here/../.."
rm -rf display && mkdir -p display/shaders && cp -R "$here/shim/." display/
cp "$root"/vita3k/renderer/src/metal/{switch_display.mm,metal_prelude.h,msl_translate.h,msl_translate.cpp} display/
python3 - <<'P'
p = "display/switch_display.mm"; s = open(p).read()
a = "CADisplayLink *link = [CADisplayLink displayLinkWithTarget:self selector:@selector(refresh:)];"
assert s.count(a) == 1
# (a Mac without a screen never says when a picture was shown)
b = "if (!owner || shown.presentedTime <= 0)\n            return;"
assert s.count(b) == 1 and s.count("owner->note_shown(shown.presentedTime);") == 1
s = s.replace(b, "if (!owner)\n            return;").replace("owner->note_shown(shown.presentedTime);", "owner->note_shown(CACurrentMediaTime());")
open(p, "w").write(s.replace(a, "HKTestLink *link = [HKTestLink new]; link.target = self; link.selector = @selector(refresh:);"))
P
for shader in "$root"/vita3k/shaders-builtin/vulkan/fg_*.comp; do
    glslang -V --target-env vulkan1.1 -o "display/shaders/$(basename "$shader").spv" "$shader" >/dev/null
done
export HK_SHADERS="$PWD/display/shaders"
brew list spirv-cross >/dev/null 2>&1 || brew install spirv-cross >/dev/null
link() {
xcrun clang++ -std=c++20 -fobjc-arc -g -O1 -Isrc -Idisplay -I"$root/vita3k/renderer/include" -I/opt/homebrew/include -I/opt/homebrew/include/spirv_cross \
  "$here/main.mm" display/switch_display.mm display/link.mm display/msl_translate.cpp -o "$1" "${@:2}" $(cat libs.txt) \
  -lspirv-cross-msl -lspirv-cross-glsl -lspirv-cross-core -framework MetalFX \
  -framework Foundation -framework Metal -framework QuartzCore -framework IOKit -framework IOSurface -framework CoreVideo \
  -framework CoreMedia -framework VideoToolbox -framework AudioToolbox -framework CoreAudio -framework AVFoundation \
  -framework Cocoa -framework Security -framework SystemConfiguration -framework CoreHaptics -framework GameController \
  -framework ForceFeedback -framework Carbon -framework UniformTypeIdentifiers -liconv -lz -lbz2 -lcompression -lresolv \
  -L"$(brew --prefix openssl@3)/lib" -lssl -lcrypto -L"$(brew --prefix brotli)/lib" -lbrotlienc -lbrotlidec -lbrotlicommon -L/opt/homebrew/lib -lfmt -llz4 -lzstd \
  > link.log 2>&1 || { grep -E "error|^ld|^  \"" link.log | grep -v "ld: warning" | head -80; exit 1; }
}
link ht
link ht-zero "$root/.ci/eden/hk_new.cpp" # objects start as zeros, as on the phone
curl -fLsS -o hbmenu.zip https://github.com/switchbrew/nx-hbmenu/releases/download/v3.6.0/nx-hbmenu_v3.6.0.zip
unzip -qo hbmenu.zip -d hb
moltenvk
export LIBVULKAN_PATH="$PWD/libMoltenVK.dylib" HK_TEST=1
program="$(find hb -name hbmenu.nro | head -1)"
# What MoltenVK says about a counter that was never started (that ended the app in Mario Kart 8)
cat > query.c <<'C'
#include <dlfcn.h>
#include <stdio.h>
#include <string.h>
#include <vulkan/vulkan.h>
#define F(n) PFN_##n n = (PFN_##n)get(i, #n)
int main(void) {
    void *h = dlopen("./libMoltenVK.dylib", RTLD_NOW); PFN_vkGetInstanceProcAddr get = (PFN_vkGetInstanceProcAddr)dlsym(h, "vkGetInstanceProcAddr"); VkInstance i = 0;
    VkApplicationInfo app = {.sType = VK_STRUCTURE_TYPE_APPLICATION_INFO, .apiVersion = VK_API_VERSION_1_2}; VkInstanceCreateInfo ic = {.sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO, .pApplicationInfo = &app};
    PFN_vkCreateInstance make = (PFN_vkCreateInstance)get(0, "vkCreateInstance"); if (make(&ic, 0, &i)) return 1;
    F(vkEnumeratePhysicalDevices); F(vkCreateDevice); F(vkCreateQueryPool); F(vkGetQueryPoolResults); F(vkResetQueryPool);
    uint32_t n = 1; VkPhysicalDevice p; vkEnumeratePhysicalDevices(i, &n, &p); float one = 1; VkDeviceQueueCreateInfo q = {.sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO, .queueCount = 1, .pQueuePriorities = &one};
    VkPhysicalDeviceVulkan12Features f = {.sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES, .hostQueryReset = 1}; VkDeviceCreateInfo dc = {.sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO, .pNext = &f, .queueCreateInfoCount = 1, .pQueueCreateInfos = &q}; VkDevice d;
    if (vkCreateDevice(p, &dc, 0, &d)) return 2; VkQueryPoolCreateInfo pc = {.sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO, .queryType = VK_QUERY_TYPE_OCCLUSION, .queryCount = 256}; VkQueryPool pool; vkCreateQueryPool(d, &pc, 0, &pool); vkResetQueryPool(d, pool, 0, 256);
    unsigned long long r[8] = {0}; printf("a counter that was never started: %d (VK_NOT_READY is 1)\n", vkGetQueryPoolResults(d, pool, 0, 8, sizeof(r), r, 8, VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WAIT_BIT)); return 0;
}
C
xcrun clang -I"$(ls -d .cache/cpm/vulkanheaders/*/include | head -1)" query.c -o query && ./query || echo "query test did not run"
failed=0
try() {
    name="$1"; shift
    rm -rf data; mkdir -p data; export HK_DATA="$PWD/data"
    export MVK_CONFIG_LOG_LEVEL=1; code=0; env "$@" "./${PROGRAM:-ht}" "$program" "${ROUNDS:-12}" "${SECONDS_EACH:-4}" > "$name.log" 2>&1 || code=$?
    echo "=== $name: exit $code, closed $(grep -c 'closed in' "$name.log" || true)"
    if [ $code != 0 ]; then failed=1; sleep 15; grep -v "^\[mvk" "$name.log" | grep -B12 -A400 "STUCK" | head -420 || true; grep -v "^\[mvk\|^	\|invalid setDrawableSize" "$name.log" | tail -30; find ~/Library/Logs/DiagnosticReports -name "ht*.ips" | head -1 | xargs -I{} python3 "$here/crash.py" {} || true; rm -f ~/Library/Logs/DiagnosticReports/ht*; find data -name "*.txt" -exec tail -25 {} +; ls -t ~/Library/Logs/DiagnosticReports 2>/dev/null | head -3; fi
}
# (hbmenu paints its picture without the GPU. These draw: ftpd with deko3d, like a game, the others with OpenGL)
games="$PWD/games"; mkdir -p "$games"
curl -fLsS -o "$games/ftpd.nro" https://github.com/mtheall/ftpd/releases/latest/download/ftpd.nro
curl -fLsS -o "$games/nxshell.nro" https://github.com/joel16/NX-Shell/releases/latest/download/NX-Shell.nro
curl -fLsS -o "$games/jksv.nro" https://github.com/J-D-K/JKSV/releases/latest/download/JKSV.nro
menu="$program"
export ROUNDS=16 SECONDS_EACH=4
try menu HK_X=1
program="$games/ftpd.nro"
ROUNDS=30 try deko HK_X=1
try deko-junk MallocPreScribble=1 MallocScribble=1
PROGRAM=ht-zero try deko-zero HK_X=1
ROUNDS=6 try deko-error HK_THROW=1
grep -c "the game closes\|PROBLEM" deko-error.log || failed=1
try deko-dynarmic HK_OLD_CPU=1
try deko-own HK_OWN=1
ROUNDS=24 SECONDS_EACH=6 try deko-free HK_FREE=1
program="$games/nxshell.nro"
SECONDS_EACH=6 try gl HK_X=1
SECONDS_EACH=6 try gl-free HK_FREE=1
program="$games/jksv.nro"
SECONDS_EACH=6 try gl2-free HK_FREE=1
program="$menu"
ROUNDS=60 SECONDS_EACH=1 try own HK_OWN=1
ROUNDS=60 SECONDS_EACH=1 try own-junk HK_OWN=1 MallocPreScribble=1 MallocScribble=1
before=$failed; ROUNDS=6 try old-home HK_OLD_HOME=1; failed=$before
grep -q "ALL DONE" old-home.log && { echo "the old way of closing HOME didn't crash: the test finds nothing"; failed=1; }
if [ -n "${HK_COMPARE:-}" ]; then
    # How it was before: shows that the test finds it
    before=$failed
    program="$games/ftpd.nro"
    ROUNDS=24 SECONDS_EACH=6 try old-deko-free HK_FREE=1 HK_OLD_FREE=1
    program="$games/nxshell.nro"
    SECONDS_EACH=6 try old-gl-free HK_FREE=1 HK_OLD_FREE=1
    failed=$before
fi
grep -rh "Hinoki cpu" data 2>/dev/null | tail -3 || true
for log in *.log; do
    grep -H "frames,\|made)" "$log" | cut -c1-150 | tail -4 || true
done
if grep -q "display ERROR\|GIVE UP" menu.log deko*.log gl*.log; then failed=1; fi
exit $failed
