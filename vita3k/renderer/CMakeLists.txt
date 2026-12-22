add_library(
	renderer
	STATIC
	src/gl/attribute_formats.cpp
	src/gl/color_formats.cpp
	src/gl/compile_program.cpp
	src/gl/draw.cpp
	src/gl/fence.cpp
	src/gl/renderer.cpp
	src/gl/ring_buffer.cpp
	src/gl/overlay_renderer.cpp
	src/gl/screen_render.cpp
	src/gl/surface_cache.cpp
	src/gl/sync_state.cpp
	src/gl/texture_formats.cpp
	src/gl/texture.cpp
	src/gl/uniforms.cpp

	src/vulkan/allocator.cpp
	src/vulkan/context.cpp
	src/vulkan/creation.cpp
	src/vulkan/frame_generation.cpp
	src/vulkan/gxm_to_vulkan.cpp
	src/vulkan/pipeline_cache.cpp
	src/vulkan/renderer.cpp
	src/vulkan/scene.cpp
	src/vulkan/overlay_renderer.cpp
	src/vulkan/screen_filters.cpp
	src/vulkan/screen_renderer.cpp
	src/vulkan/surface_cache.cpp
	src/vulkan/sync_state.cpp
	src/vulkan/texture.cpp

	src/texture/cache.cpp
	src/texture/format.cpp
	src/texture/palette.cpp
	src/texture/pvrt-dec.cpp
	src/texture/replacement.cpp
	src/texture/yuv.cpp

	src/batch.cpp
	src/creation.cpp
	src/overlap.cpp
	src/renderer.cpp
	src/scene.cpp
	src/shaders.cpp
	src/state_set.cpp
	src/sync.cpp
	src/transfer.cpp
)

target_include_directories(renderer PUBLIC include)
target_link_libraries(renderer PUBLIC display mem stb shader glutil threads config util vkutil overlay)
target_link_libraries(renderer PRIVATE dialog ddspp SDL3::SDL3 stb ffmpeg xxHash::xxhash concurrentqueue)

if(ANDROID)
	target_link_libraries(renderer PRIVATE android adrenotools)
endif()

if(APPLE)
	target_sources(renderer PRIVATE src/vulkan/metal_layer.mm src/vulkan/metalfx_metal.mm src/vulkan/metalfx_filter.cpp)
	set_source_files_properties(src/vulkan/metalfx_metal.mm PROPERTIES COMPILE_FLAGS "-fobjc-arc")
	if(IOS)
		target_link_libraries(renderer PRIVATE "-framework QuartzCore" "-framework UIKit" "-framework Metal" "-framework MetalFX")
	else()
		target_link_libraries(renderer PRIVATE "-framework QuartzCore" "-framework Cocoa")
	endif()
endif()

if(IOS)
	# The native Metal renderer (renderer/metal): Objective-C++ with ARC, shaders through SPIRV-Cross
	set(METAL_RENDERER_SOURCES
		src/metal/buffers.mm
		src/metal/formats.mm
		src/metal/frame_generation.mm
		src/metal/overlay.mm
		src/metal/pipeline.mm
		src/metal/present.mm
		src/metal/renderer.mm
		src/metal/scene.mm
		src/metal/surface.mm
		src/metal/switch_display.mm
		src/metal/texture.mm
	)
	target_sources(renderer PRIVATE ${METAL_RENDERER_SOURCES} src/metal/msl_translate.cpp)
	set_source_files_properties(${METAL_RENDERER_SOURCES} PROPERTIES COMPILE_FLAGS "-fobjc-arc -ferror-limit=0")
	target_compile_definitions(renderer PUBLIC VITA3K_HAS_METAL=1)
	target_link_libraries(renderer PRIVATE spirv-cross-msl)
endif()

if(X11_FOUND)
	target_link_libraries(renderer PRIVATE ${X11_LIBRARIES})
	target_include_directories(renderer PRIVATE ${X11_INCLUDE_DIR})
endif()

if(WAYLAND_FOUND)
	target_link_libraries(renderer PRIVATE ${WAYLAND_LIBRARIES})
	target_include_directories(renderer PRIVATE ${WAYLAND_INCLUDE_DIRS})
endif()

if ("${CMAKE_CXX_COMPILER_ID}" MATCHES "Clang")
	# silence all vma warnings
	target_compile_options(renderer PRIVATE "-Wno-nullability-completeness")
endif()

# Marshmallow Tracy linking
if(TRACY_ENABLE_ON_CORE_COMPONENTS)
	target_link_libraries(renderer PRIVATE tracy)
endif()
