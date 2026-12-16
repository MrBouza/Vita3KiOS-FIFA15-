# CMake toolchain: iOS (arm64) from Linux, with clang and LLD. HINOKI_IOS_SDK (iPhoneOS.sdk) and
# HINOKI_LD (ld64.lld) come from the environment, set by build.sh. Also used by vcpkg for its ports.
set(CMAKE_SYSTEM_NAME iOS)
set(CMAKE_SYSTEM_PROCESSOR arm64)
set(CMAKE_OSX_ARCHITECTURES arm64 CACHE STRING "")
set(CMAKE_OSX_DEPLOYMENT_TARGET 15.0 CACHE STRING "")
set(CMAKE_OSX_SYSROOT "$ENV{HINOKI_IOS_SDK}" CACHE PATH "")

set(_target arm64-apple-ios15.0)
foreach(_lang C CXX OBJC OBJCXX ASM)
	set(CMAKE_${_lang}_COMPILER_TARGET ${_target})
endforeach()
set(_bin "$ENV{HINOKI_CLANG_BIN}")
set(CMAKE_C_COMPILER "${_bin}/clang")
set(CMAKE_CXX_COMPILER "${_bin}/clang++")
set(CMAKE_OBJC_COMPILER "${_bin}/clang")
set(CMAKE_OBJCXX_COMPILER "${_bin}/clang++")
set(CMAKE_ASM_COMPILER "${_bin}/clang")

# LLVM's versions of Apple's tools, in tools/
set(_tools "${CMAKE_CURRENT_LIST_DIR}/tools")
foreach(_tool AR RANLIB LIBTOOL LIPO OTOOL NM STRIP INSTALL_NAME_TOOL)
	string(TOLOWER ${_tool} _name)
	set(CMAKE_${_tool} "${_tools}/${_name}" CACHE FILEPATH "" FORCE)
endforeach()

set(_link "-fuse-ld=lld --ld-path=$ENV{HINOKI_LD} $ENV{HINOKI_EXTRA_LDFLAGS}")
set(CMAKE_EXE_LINKER_FLAGS_INIT "${_link}")
set(CMAKE_SHARED_LINKER_FLAGS_INIT "${_link}")
set(CMAKE_MODULE_LINKER_FLAGS_INIT "${_link}")

# Libraries and headers come from the SDK and vcpkg, never from this Linux system
set(CMAKE_FIND_ROOT_PATH "$ENV{HINOKI_IOS_SDK}")
set(CMAKE_FIND_ROOT_PATH_MODE_PROGRAM NEVER)
set(CMAKE_FIND_ROOT_PATH_MODE_LIBRARY BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_INCLUDE BOTH)
set(CMAKE_FIND_ROOT_PATH_MODE_PACKAGE BOTH)
set(CMAKE_IGNORE_PREFIX_PATH "/usr;/usr/local")
# Test programs are bundles on iOS: without this, projects that install theirs need a destination
set(CMAKE_MACOSX_BUNDLE OFF)
set(CMAKE_XCODE_ATTRIBUTE_CODE_SIGNING_ALLOWED NO)
