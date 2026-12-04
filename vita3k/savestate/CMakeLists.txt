add_library(
	savestate
	STATIC
	include/savestate/savestate.h
	src/savestate.cpp
)

target_include_directories(savestate PUBLIC include)
target_link_libraries(savestate PUBLIC util)
target_link_libraries(savestate PRIVATE display emuenv gxm io kernel mem modules packages renderer stb)
if(TARGET hinoki_zstd)
	target_link_libraries(savestate PRIVATE hinoki_zstd)
endif()
