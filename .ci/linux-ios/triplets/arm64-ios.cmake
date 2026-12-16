# .ci/vcpkg-triplets/arm64-ios.cmake, built with this folder's toolchain
include("${CMAKE_CURRENT_LIST_DIR}/../../vcpkg-triplets/arm64-ios.cmake")
set(VCPKG_CHAINLOAD_TOOLCHAIN_FILE "${CMAKE_CURRENT_LIST_DIR}/../toolchain.cmake")
set(VCPKG_OSX_SYSROOT "$ENV{HINOKI_IOS_SDK}")
set(VCPKG_BUILD_TYPE release)
if(PORT STREQUAL "curl")
	# New in iOS 27's SDK: curl finds them, then can't use them on the older iOS versions Hinoki runs on
	set(VCPKG_CMAKE_CONFIGURE_OPTIONS -DHAVE_PIPE2=0 -DHAVE_ACCEPT4=0)
endif()
