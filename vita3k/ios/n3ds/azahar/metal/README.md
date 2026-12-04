# Native Metal renderer for the 3DS core

These files are the native Metal renderer of **Neroli** by **JMillz269**
(https://github.com/JMillz269/Neroli, commit `b701d94199e2b7b260457f687ea72105db2a2bfd`), an iOS port of
Azahar. They are taken as they are, under their own licence: **GPLv3 or any later version** (see each
file's header).

- `src/video_core/renderer_metal/`: the renderer (Objective-C++, ARC)
- `src/video_core/shader/generator/msl_*`: the Metal Shading Language shader generators
- `src/common/frame_cost.h`: the frame timing counters the renderer reports

`../apply.py` copies them into the Azahar checkout and makes the small edits that let Azahar pick the
renderer (`Settings::GraphicsAPI::Metal`, the `is_metal` shader profile flag, the CMake sources). The
build turns it on with `-DENABLE_METAL=ON` (`.ci/build-azahar-ios.sh`). Hinoki chooses it with the
3DS setting `graphics_api` = `3` (Vulkan is `2`).

To update: copy the same paths from a newer Neroli commit and change the commit above.
