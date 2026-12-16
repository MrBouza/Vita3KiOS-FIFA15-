#!/usr/bin/env bash
# Builds Hinoki's unsigned IPA on Linux. Runs in the container: use ./hinoki-linux build.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
repo="$(cd "$here/../.." && pwd)"
cache="${HINOKI_LINUX_CACHE:-/cache}"
jobs="${JOBS:-$(nproc)}"
source "$here/env.sh"

[[ -d "$HINOKI_IOS_SDK" ]] || { echo "No iOS SDK yet: run ./hinoki-linux sdk <Xcode_*.xip>" >&2; exit 1; }
# xcrun, and LLVM's ar and ranlib, which index Linux and iOS objects alike. The rest of tools/ stays out of
# PATH: cc would also replace the compiler vcpkg builds its own Linux helpers with
export PATH="$here/shims:$PATH"
# The repository belongs to another user inside the container
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0='*'
export CCACHE_DIR="$cache/ccache" CCACHE_BASEDIR="$repo" CCACHE_MAXSIZE=10G
export CCACHE_SLOPPINESS=time_macros,include_file_mtime,include_file_ctime

cd "$repo"
if git submodule status --recursive | grep -q '^-'; then
    echo "== Downloading Hinoki's dependencies (once)"
    git submodule update --init --recursive --depth 1 --jobs 8
fi

# The vcpkg version the repository's library versions come from
export VCPKG_ROOT="$cache/vcpkg"
export VCPKG_DEFAULT_BINARY_CACHE="$cache/vcpkg-binaries" VCPKG_DISABLE_METRICS=1
mkdir -p "$VCPKG_DEFAULT_BINARY_CACHE"
if [[ ! -x "$VCPKG_ROOT/vcpkg" ]]; then
    echo "== Setting up vcpkg (once)"
    [[ -d "$VCPKG_ROOT/.git" ]] || git clone -q --filter=blob:none https://github.com/microsoft/vcpkg "$VCPKG_ROOT"
    "$VCPKG_ROOT/bootstrap-vcpkg.sh" -disableMetrics
fi

for shader in vita3k/shaders-builtin/vulkan/fg_*.comp; do
    [[ -e "$shader" ]] || continue
    glslangValidator -V --target-env vulkan1.1 -o "$shader.spv" "$shader" > /dev/null
done

build="$cache/build"
if [[ ! -f "$build/build.ninja" ]]; then
    echo "== Configuring (the first time also builds OpenSSL, curl and Boost)"
    # Configuring applies Hinoki's patches to these, and can't tell that they are already there once a later
    # patch has touched the same lines: start from clean copies
    git submodule update --force --recursive external/sdl external/dynarmic
    for patched in external/sdl external/dynarmic; do
        git -C "$patched" checkout -q -- .
        git -C "$patched" clean -qfd
    done
    cmake -S . -B "$build" -G Ninja \
        -DCMAKE_BUILD_TYPE=Release \
        -DCMAKE_TOOLCHAIN_FILE="$VCPKG_ROOT/scripts/buildsystems/vcpkg.cmake" \
        -DVCPKG_CHAINLOAD_TOOLCHAIN_FILE="$here/toolchain.cmake" \
        -DVCPKG_TARGET_TRIPLET=arm64-ios \
        -DVCPKG_OVERLAY_TRIPLETS="$here/triplets" \
        -DUSE_LTO=NEVER \
        -DCMAKE_DISABLE_PRECOMPILE_HEADERS=ON \
        -DCMAKE_POLICY_VERSION_MINIMUM=3.5 ||
        {
            rm -f "$build/build.ninja"
            # vcpkg only names the log of a library that failed: show what went wrong
            log="$(grep -oE '/[^ ]+-out\.log' "$build/vcpkg-manifest-install.log" 2> /dev/null | tail -1 || true)"
            if [[ -f "$log" ]]; then
                echo "== From $log:"
                grep -E 'error:|undefined|FAILED' -A4 "$log" | cut -c1-300 | head -40 || true
            fi
            exit 1
        }
fi

echo "== Building with $jobs jobs"
cmake --build "$build" --target vita3k -j "$jobs"

app="$(find "$build" -name Vita3K.app -type d | head -1)"
[[ -n "$app" ]] || { echo "Vita3K.app wasn't built" >&2; exit 1; }
python3 "$here/package.py" --repo "$repo" --app "$app" --sdk "$HINOKI_IOS_SDK" --out "$repo/artifacts" \
    --core "$cache/core/libazahar_hinoki.dylib"
