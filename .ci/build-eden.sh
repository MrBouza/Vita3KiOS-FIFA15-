#!/usr/bin/env bash
# Pinned GPL-3.0-or-later Eden iOS port. Keep its static SDL and C++ symbols local.
set -euo pipefail
app="$(cd "$1" && pwd)"
here="$(cd "$(dirname "$0")" && pwd)"
cache_tool="$here/eden/cache.py"
if python3 "$cache_tool" restore "$app"; then
    echo "Reusing verified Eden and MoltenVK. Skipping checkout and compilation."
    touch "$app.ready"
    exit 0
fi
work="$(mktemp -d "${RUNNER_TEMP:-/tmp}/eden.XXXXXXXX")"
trap 'rm -rf "$work"' EXIT
cd "$work"
git init -q
revision=753260d400aeb1e79fc62aed98171343ebef5791
for delay in 0 3 10; do
    sleep "$delay"
    if git fetch --depth=1 https://github.com/kiddreads/eden-ios.git "$revision"; then break; fi
done
test "$(git rev-parse FETCH_HEAD)" = "$revision"
git checkout -q --detach FETCH_HEAD
python3 "$here/eden/adapt.py"
for tool in ninja ccache glslang; do
    command -v "$tool" >/dev/null || brew install "$tool"
done
export EDEN_MOLTENVK_REQUIRED=1
export EDEN_MOLTENVK_TARBALL="$PWD/MoltenVK-ios.tar"
curl -fLsS --retry 4 --retry-all-errors -o "$EDEN_MOLTENVK_TARBALL" \
    https://github.com/V380-Ori/Ryujinx.MoltenVK/releases/download/v1.4.1-ryujinx/MoltenVK-ios.tar
bash ci/fetch-moltenvk.sh
bash ci/fetch-moltenvk.sh --embed "$app"
test -s "$app/Frameworks/libMoltenVK.dylib"
sdk="$(xcrun --sdk iphoneos --show-sdk-path)"
target=arm64-apple-ios16.0
# Make temporary checkout paths reusable in the compiler cache.
export CCACHE_BASEDIR="$PWD"
export CCACHE_NOHASHDIR=1
# On case-insensitive macOS src/network/network.h shadows Apple's Network framework.
mkdir include-ios
ln -s ../src/libretro_core include-ios/libretro_core
for file in src/ios/Bridge/*.m; do
    xcrun clang -target "$target" -isysroot "$sdk" -fobjc-arc -fmodules -O2 -Iinclude-ios -Isrc/ios/App -c "$file"
done
xcrun clang++ -target "$target" -isysroot "$sdk" -std=c++20 -O2 -c "$here/eden/hk_new.cpp"
xcrun swiftc -emit-object -whole-module-optimization -module-name HinokiEden -swift-version 5 -O \
    -sdk "$sdk" -target "$target" -I include-ios -I src/ios/App \
    -import-objc-header src/ios/Bridge/Eden-Bridging-Header.h src/ios/App/*.swift -o frontend.o
touch "$app.ready"
BUILD_DIR=build-ios
# A12 and later (EdenHost in SettingsView.swift checks): single-instruction atomics for the locks and
# reference counts the emulated cores share, and tuning for these chips instead of the A7.
configure_eden() {
cmake -B "$BUILD_DIR" -G Ninja \
  -DCMAKE_TOOLCHAIN_FILE="$PWD/CMakeModules/toolchains/iOS.cmake" \
  -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_C_FLAGS=-mcpu=apple-a12 -DCMAKE_CXX_FLAGS=-mcpu=apple-a12 \
  -DENABLE_QT=OFF \
  -DENABLE_QT_TRANSLATION=OFF \
  -DYUZU_CMD=OFF \
  -DYUZU_ROOM=OFF \
  -DYUZU_ROOM_STANDALONE=OFF \
  -DENABLE_CUBEB=OFF \
  -DENABLE_LIBUSB=OFF \
  -DENABLE_WEB_SERVICE=OFF \
  -DENABLE_UPDATE_CHECKER=OFF \
  -DUSE_DISCORD_PRESENCE=OFF \
  -DENABLE_WIFI_SCAN=OFF \
  -DYUZU_TESTS=OFF \
  -DBUILD_TESTING=OFF \
  -DENABLE_LIBRETRO=ON \
  -DUSE_CCACHE=ON \
  -DYUZU_DISABLE_LLVM=ON \
  -DYUZU_USE_BUNDLED_FFMPEG=ON \
  -DYUZU_USE_BUNDLED_SIRIT=ON \
  -DYUZU_DOWNLOAD_TIME_ZONE_DATA=ON \
  -DYUZU_DOWNLOAD_ANDROID_VVL=OFF \
  2>&1 | tee configure.log
}
# Reuse the already downloaded CPM dependencies on a transient network error.
if ! configure_eden; then
    grep -Eiq 'could not resolve|timed out|HTTP (429|5[0-9][0-9])|connection reset|RPC failed|failed to clone' configure.log || exit 1
    sleep 5
    configure_eden
fi
cmake --build "$BUILD_DIR" --target eden_libretro --parallel "${EDEN_JOBS:-$(sysctl -n hw.ncpu)}"
bash ci/generate-link-flags.sh "$PWD/link-flags.txt" "$PWD/$BUILD_DIR"
frameworks=(-framework MetalFX)
while read -r fw; do frameworks+=(-framework "$fw"); done < <(sed -nE 's/.*- sdk: ([a-zA-Z0-9]+)\.framework.*/\1/p' src/ios/project.yml)
out="$app/Frameworks/libHinokiEden.dylib"
xcrun clang++ -dynamiclib -target "$target" -isysroot "$sdk" -ObjC ./*.o @link-flags.txt \
    -L"$(xcode-select -p)/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos" -L"$sdk/usr/lib/swift" \
    -Wl,-dead_strip,-install_name,@rpath/libHinokiEden.dylib,-exported_symbol,_hinoki_eden_controller \
    "${frameworks[@]}" -o "$out"
# The unstripped library goes to a separate CI artifact (never into the app): crash backtraces give
# offsets from hinoki_eden_controller, and its symbol table turns those into Eden's function names.
symbols="${EDEN_SYMBOLS_DIR:-${RUNNER_TEMP:-/tmp}/eden-symbols}"
mkdir -p "$symbols"
cp "$out" "$symbols/libHinokiEden-unstripped.dylib" || echo "Could not keep Eden symbols."
xcrun strip -x "$out"
nm -gU "$out" | grep _hinoki_eden_controller
cp LICENSE.txt "$app/Eden-License.txt"
cp build-ios/moltenvk/PROVENANCE.txt "$app/MoltenVK-Provenance.txt"
python3 "$cache_tool" check "$app"
python3 "$cache_tool" save "$app" || echo "Eden cache write failed. Using verified local build."
