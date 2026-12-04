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

// Save states: the NGS audio engine. Its systems, racks and voices are C++ objects placed in guest
// memory (their bytes come back with the memory, but their vectors and host pointers don't). Saving
// writes what they hold; loading builds them again over their guest bytes. The decoders and
// resamplers are not saved: the modules make them again from their logical state, as they already
// do when a voice starts. The payload of the player, ATRAC9 and envelope modules follows the
// experimental quick states of Vita3K Enhanced (Unofficial) by mohawku-bit.

#include <string>

struct MemState;

namespace state {
class Writer;
class Reader;
} // namespace state

namespace ngs {
struct State;

// With every guest thread held: whether NGS can be saved now (no update or release half done)
bool snapshot_ready(State &ngs, std::string &why);
void save_snapshot(State &ngs, const MemState &mem, state::Writer &out);
// After the memory came back. ngs_enabled: the setting of this launch.
bool load_snapshot(State &ngs, const MemState &mem, state::Reader &in, bool ngs_enabled);
} // namespace ngs
