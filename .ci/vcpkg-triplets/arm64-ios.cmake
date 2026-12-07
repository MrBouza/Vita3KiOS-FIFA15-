# vcpkg's arm64-ios, with the oldest iOS Hinoki runs on: without it the libraries are built for the
# SDK's own iOS version and can call into system libraries an older iOS doesn't have
set(VCPKG_TARGET_ARCHITECTURE arm64)
set(VCPKG_CRT_LINKAGE dynamic)
set(VCPKG_LIBRARY_LINKAGE static)
set(VCPKG_CMAKE_SYSTEM_NAME iOS)
set(VCPKG_OSX_ARCHITECTURES arm64)
set(VCPKG_OSX_DEPLOYMENT_TARGET 15.0)
