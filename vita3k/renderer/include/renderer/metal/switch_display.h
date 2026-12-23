// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License along
// with this program; if not, write to the Free Software Foundation, Inc.,
// 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

#pragma once

// Shows a Switch game's pictures with MetalFX and frame generation. The Switch core draws into Metal
// textures of its own and hands them over as they are: nothing is copied through the CPU. While the game is
// slower than the display, a picture is made for every refresh (picture_clock.h says of which moment).
//
// Plain C types only: the Switch core calls this through a table of functions (.ci/eden/HinokiHost.h).

#include <cstdint>
#include <string>

namespace renderer::metal::switch_display {

// pictures the core may have out at once: one being drawn, one on the GPU, the three that in-between
// pictures are made from, one on its way back
constexpr int SLOTS = 6;

struct Options {
    bool generate = false; // in-between frames
    bool upscale = false; // MetalFX
    unsigned target_hz = 0; // 0: as many as the display takes
    unsigned output_height = 0; // 0: the display's own
    bool (*can_present)() = nullptr; // false while a menu is open or the app is hidden
};

// Main thread. `layer` is the CAMetalLayer of the game's view: the pictures go into a layer of their
// own on top of it. False when there is nothing to do or Metal refused: the core presents by itself.
bool open(void *layer, const Options &options, const std::string &assets);
void layout(void *layer);
void close();

// Any thread
bool active();
// The core could not hand over textures: back to its own presentation
void give_up();
// The size to draw a game's picture at, from the size the game drew it
void picture_size(unsigned source_width, unsigned source_height, unsigned &width, unsigned &height);
// A free slot (-1: all are on their way to the screen, this picture is skipped)
int take();
void give_back(int slot);
// The GPU has finished `texture` (id<MTLTexture>). The slot is free again once it was shown.
// `time_ns`: when the game handed the picture over (steady clock)
void show(int slot, void *texture, int64_t time_ns);

// Pictures that reached the screen per second, 0 when nothing was shown lately
double rate();
// What happened since the last call, for the log
std::string report();

} // namespace renderer::metal::switch_display
