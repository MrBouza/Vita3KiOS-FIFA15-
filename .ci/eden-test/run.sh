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
RETRO_API void retro_deinit() {
''')
# Switches, to find out which change is to blame
edit("src/common/hk_wait.h", "        const std::uint32_t limit = hk_look_ns.load(std::memory_order_relaxed);", '        static const bool off = std::getenv("HK_NO_LOOK") != nullptr;\n        const std::uint32_t limit = off ? 0 : hk_look_ns.load(std::memory_order_relaxed);')
edit("src/common/hk_wait.h", "#include <cstdint>\n", "#include <cstdint>\n#include <cstdlib>\n")
edit("src/hid_core/hid_core.cpp", "        while (setting_up.test_and_set(std::memory_order_acquire)) {", '        while (!std::getenv("HK_NO_LOCK") && setting_up.test_and_set(std::memory_order_acquire)) {')
edit("src/hid_core/hid_core.cpp", "#include <atomic>\n", "#include <atomic>\n#include <cstdlib>\n")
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
if ! curl -fLsS -o mvk.tar https://github.com/V380-Ori/Ryujinx.MoltenVK/releases/download/v1.4.1-ryujinx/MoltenVK-macos.tar; then
    brew install molten-vk >/dev/null; cp "$(brew --prefix molten-vk)/lib/libMoltenVK.dylib" .
else
    tar xf mvk.tar; cp "$(find . -name libMoltenVK.dylib -not -path './.cache/*' | head -1)" ./libMoltenVK.dylib || true
fi
export LIBVULKAN_PATH="$PWD/libMoltenVK.dylib" HK_TEST=1
program="$(find hb -name hbmenu.nro | head -1)"
failed=0
try() {
    name="$1"; shift
    rm -rf data; mkdir -p data; export HK_DATA="$PWD/data"
    export MVK_CONFIG_LOG_LEVEL=1; code=0; env "$@" "./${PROGRAM:-ht}" "$program" "${ROUNDS:-12}" "${SECONDS_EACH:-4}" > "$name.log" 2>&1 || code=$?
    echo "=== $name: exit $code, closed $(grep -c 'closed in' "$name.log" || true)"
    if [ $code != 0 ]; then failed=1; sleep 15; grep -v "^\[mvk" "$name.log" | grep -B12 -A400 "STUCK" | head -420 || true; grep -v "^\[mvk\|^	\|invalid setDrawableSize" "$name.log" | tail -30; find ~/Library/Logs/DiagnosticReports -name "ht*.ips" | head -1 | xargs -I{} python3 "$here/crash.py" {} || true; rm -f ~/Library/Logs/DiagnosticReports/ht*; find data -name "*.txt" -exec tail -25 {} +; ls -t ~/Library/Logs/DiagnosticReports 2>/dev/null | head -3; fi
}
export ROUNDS=24 SECONDS_EACH=4
try all HK_X=1
# The core's own presentation only (MetalFX and frame generation off)
ROUNDS=80 SECONDS_EACH=1 try own HK_OWN=1
ROUNDS=80 SECONDS_EACH=1 try own-junk HK_OWN=1 MallocPreScribble=1 MallocScribble=1
# Fresh memory full of junk: finds everything that is used before it has a value
try junk MallocPreScribble=1 MallocScribble=1
PROGRAM=ht-zero try zero HK_X=1
if [ $failed = 1 ]; then
    try no-look HK_NO_LOOK=1
fi
grep "display\|frames," all.log junk.log zero.log | grep -v "closed in" | head -90 || true
if grep -q "display ERROR\|GIVE UP" all.log junk.log zero.log; then failed=1; fi
exit $failed
