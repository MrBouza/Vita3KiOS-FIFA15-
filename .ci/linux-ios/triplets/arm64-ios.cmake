# .ci/vcpkg-triplets/arm64-ios.cmake, built with this folder's toolchain
include("${CMAKE_CURRENT_LIST_DIR}/../../vcpkg-triplets/arm64-ios.cmake")
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchain.cmake")
set(VCPKG_OSX_SYSROOT "$ENV{HINOKI_IOS_SDK}")
set(VCPKG_BUILD_TYPE release)
