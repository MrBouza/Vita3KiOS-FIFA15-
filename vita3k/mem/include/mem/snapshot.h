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

// Save states: the guest memory's layout (what is allocated where) and its contents, which the
// save state writer streams range by range so a whole game's memory is never copied at once.

#include <mem/util.h>

#include <cstdint>
#include <string>
#include <utility>
#include <vector>

struct MemState;

namespace state {
class Writer;
class Reader;
} // namespace state

namespace mem_snapshot {

struct Allocation {
    // In 4 KiB guest pages
    uint32_t first_page = 0;
    uint32_t page_count = 0;
};

struct Layout {
    std::vector<uint32_t> allocator_words;
    uint64_t allocator_max_offset = 0;
    std::vector<Allocation> allocations;
    std::vector<std::pair<int, std::string>> page_names;
};

constexpr uint32_t PAGE_SIZE = 4096;

Layout capture_layout(MemState &mem);
void write_layout(state::Writer &out, const Layout &layout);
bool read_layout(state::Reader &in, Layout &layout);

// Takes away every protection that would fault a read (surfaces the GPU owns): their trackers are
// told, as for a read, so the memory holds what they hold. Before reading the memory for a state.
void release_read_protections(MemState &mem);

// Copies guest memory out or in, following the page table (memory mapped for the GPU lives elsewhere)
void read_range(const MemState &mem, Address address, uint32_t size, uint8_t *out);
void write_range(MemState &mem, Address address, uint32_t size, const uint8_t *in);

// Replaces what the boot allocated with the saved layout: pages the state doesn't use are given
// back, the ones it does are made accessible (their contents come next), and every protection goes
bool apply_layout(MemState &mem, const Layout &layout, std::string &error);

// Whether the allocation holds the null page, which is never read or written
bool is_null_allocation(const MemState &mem, const Allocation &allocation);

} // namespace mem_snapshot
