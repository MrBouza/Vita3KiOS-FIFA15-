# Where the tools are, for build.sh, toolchain.cmake, shims/ and tools/ (sourced). Set any of these to override.
# (xtool ignores HOME: hinoki-linux sets XDG_CONFIG_HOME so the SDK lands in the folder that is kept)
sdk_bundle="${HINOKI_SDK_BUNDLE:-${XDG_CONFIG_HOME:-$HOME/.config}/swiftpm/swift-sdks/darwin.artifactbundle}"
export HINOKI_PLATFORM_DIR="${HINOKI_PLATFORM_DIR:-$sdk_bundle/Developer/Platforms/iPhoneOS.platform}"
export HINOKI_IOS_SDK="${HINOKI_IOS_SDK:-$HINOKI_PLATFORM_DIR/Developer/SDKs/iPhoneOS.sdk}"
toolchain_lib="$sdk_bundle/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib"
export HINOKI_SWIFT_RESOURCES="${HINOKI_SWIFT_RESOURCES:-$toolchain_lib/swift}"
export HINOKI_CLANG_BIN="${HINOKI_CLANG_BIN:-/usr/bin}"
export HINOKI_SWIFTC="${HINOKI_SWIFTC:-/usr/bin/swiftc}"
export HINOKI_LD="${HINOKI_LD:-$sdk_bundle/toolset/bin/ld64.lld}"
export HINOKI_LLVM_BIN="${HINOKI_LLVM_BIN:-$(ls -d /usr/lib/llvm-*/bin 2> /dev/null | sort -V | tail -1)}"
# Apple's compiler runtime (@available checks need it): LLVM for Linux doesn't come with it
if [[ -z "${HINOKI_EXTRA_LDFLAGS+set}" ]]; then
    HINOKI_EXTRA_LDFLAGS="$(ls "$toolchain_lib"/clang/*/lib/darwin/libclang_rt.ios.a 2> /dev/null | tail -1 || true)"
fi
export HINOKI_EXTRA_LDFLAGS
