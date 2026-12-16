# Swift for the Ninja build on Linux (the Xcode build lets Xcode do this). CMake can't mix Swift and C++ in
# one target outside Xcode, so each target's Swift files are compiled on their own into one object file.
set(HINOKI_SWIFT_RESOURCES "$ENV{HINOKI_SWIFT_RESOURCES}")
set(HINOKI_PLATFORM_DIR "$ENV{HINOKI_PLATFORM_DIR}")

# hinoki_add_swift(<target> MODULE <name> SOURCES ... [BRIDGING_HEADER <h>] [INCLUDES ...] [FLAGS ...])
function(hinoki_add_swift target)
	cmake_parse_arguments(ARG "" "MODULE;BRIDGING_HEADER" "SOURCES;INCLUDES;FLAGS" ${ARGN})
	set(sources "")
	foreach(source IN LISTS ARG_SOURCES)
		get_filename_component(source "${source}" ABSOLUTE)
		list(APPEND sources "${source}")
	endforeach()
	set(flags "")
	set(headers "")
	if(ARG_BRIDGING_HEADER)
		list(APPEND flags -import-objc-header "${ARG_BRIDGING_HEADER}")
		# Headers it includes: a change there has to recompile the Swift side too
		get_filename_component(header_dir "${ARG_BRIDGING_HEADER}" DIRECTORY)
		file(GLOB headers "${header_dir}/*.h" "${header_dir}/../*/*.h")
	endif()
	foreach(dir IN LISTS ARG_INCLUDES)
		list(APPEND flags -I "${dir}" -Xcc "-I${dir}")
	endforeach()
	set(object "${CMAKE_CURRENT_BINARY_DIR}/${target}_swift.o")
	set(list "${CMAKE_CURRENT_BINARY_DIR}/${target}_swift.rsp")
	string(REPLACE ";" "\"\n\"" quoted "${sources}")
	file(GENERATE OUTPUT "${list}" CONTENT "\"${quoted}\"\n")
	add_custom_command(OUTPUT "${object}"
		COMMAND "$ENV{HINOKI_SWIFTC}" -target arm64-apple-ios15.0 -sdk "${CMAKE_OSX_SYSROOT}"
			-resource-dir "${HINOKI_SWIFT_RESOURCES}"
			-external-plugin-path "${HINOKI_PLATFORM_DIR}/Developer/usr/lib/swift/host/plugins#${HINOKI_PLATFORM_DIR}/Developer/usr/bin/swift-plugin-server"
			-module-cache-path "${CMAKE_BINARY_DIR}/swift-modules"
			-module-name ${ARG_MODULE} -swift-version 5 -O -wmo -parse-as-library -suppress-warnings
			-Xfrontend -enable-cross-import-overlays
			${flags} ${ARG_FLAGS} -emit-object -o "${object}" "@${list}"
		DEPENDS ${sources} ${headers} "${list}"
		COMMENT "Compiling Swift for ${target}"
		VERBATIM)
	set_source_files_properties("${object}" PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)
	target_sources(${target} PRIVATE "${object}")
	# Swift's libraries: part of iOS, plus the small compatibility ones that ship with the compiler
	target_link_directories(${target} PRIVATE "${CMAKE_OSX_SYSROOT}/usr/lib/swift" "${HINOKI_SWIFT_RESOURCES}/iphoneos")
	target_link_options(${target} PRIVATE "SHELL:-Xlinker -rpath -Xlinker /usr/lib/swift")
endfunction()
