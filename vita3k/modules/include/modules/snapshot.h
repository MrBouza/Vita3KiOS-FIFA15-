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

// Save states: the parts of the HLE modules that live in host objects. Several modules place C++
// objects (with host pointers) in guest memory: GXM contexts, render targets, sync objects, shader
// patchers and programs, fibers. Their guest bytes come back with the memory, and these functions
// make their host parts again. The inventory of those objects follows the experimental quick states
// of Vita3K Enhanced (Unofficial) by mohawku-bit.

#include <string>

struct EmuEnvState;

namespace state {
class Writer;
class Reader;
} // namespace state

namespace modules_snapshot {

// GXM
// The display queue has nothing pending and runs no callback
bool gxm_display_idle(EmuEnvState &emuenv);
// With every thread held and the GPU finished: whether GXM can be saved now (no scene or command
// list half recorded, no program still compiling). Why not otherwise.
bool gxm_ready(EmuEnvState &emuenv, std::string &why);
void gxm_save(EmuEnvState &emuenv, state::Writer &out);
// After the memory came back, with the render thread running: makes the GXM host objects again
bool gxm_load(EmuEnvState &emuenv, state::Reader &in);

// The other modules with host state (memory blocks, fibers, audio decoders, shared framebuffer)
bool modules_ready(EmuEnvState &emuenv, std::string &why);
void modules_save(EmuEnvState &emuenv, state::Writer &out);
bool modules_load(EmuEnvState &emuenv, state::Reader &in);

// The modules' own parts, each in its module's file
namespace parts {
void sysmem_save(EmuEnvState &emuenv, state::Writer &out);
bool sysmem_load(EmuEnvState &emuenv, state::Reader &in);
void fiber_save(EmuEnvState &emuenv, state::Writer &out);
bool fiber_load(EmuEnvState &emuenv, state::Reader &in);
void audiodec_save(EmuEnvState &emuenv, state::Writer &out);
bool audiodec_load(EmuEnvState &emuenv, state::Reader &in);
void videodec_save(EmuEnvState &emuenv, state::Writer &out);
bool videodec_ready(EmuEnvState &emuenv);
bool videodec_load(EmuEnvState &emuenv, state::Reader &in, bool has_history);
void sharedfb_save(EmuEnvState &emuenv, state::Writer &out);
bool sharedfb_load(EmuEnvState &emuenv, state::Reader &in);
void mjpeg_save(EmuEnvState &emuenv, state::Writer &out);
bool mjpeg_load(EmuEnvState &emuenv, state::Reader &in);
// After a load: netctl's ad hoc thread, when the game had initialised netctl
void netctl_restart(EmuEnvState &emuenv, int thread_id);
// Whether a video player is open (they can't be saved yet)
bool avplayer_in_use(EmuEnvState &emuenv);
} // namespace parts

} // namespace modules_snapshot
