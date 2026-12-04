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

#include <mem/functions.h>
#include <mem/snapshot.h>
#include <mem/state.h>

#include <util/align.h>
#include <util/log.h>
#include <util/state_stream.h>

#include <algorithm>
#include <cstring>

#ifndef _WIN32
#include <sys/mman.h>
#endif

namespace mem_snapshot {

namespace {

constexpr uint64_t TOTAL_PAGES = (uint64_t(1) << 32) / PAGE_SIZE;

uint8_t *host_of(const MemState &mem, Address address) {
    uint8_t *base = mem.use_page_table ? mem.page_table[address / PAGE_SIZE] : mem.memory.get();
    return base + address;
}

} // namespace

Layout capture_layout(MemState &mem) {
    const std::lock_guard<std::mutex> lock(mem.generation_mutex);
    Layout layout;
    layout.allocator_words = mem.allocator.words;
    layout.allocator_max_offset = mem.allocator.max_offset;
    for (uint64_t page = 0; page < TOTAL_PAGES; page++) {
        const AllocMemPage &entry = mem.alloc_table[page];
        if (!entry.allocated)
            continue;
        layout.allocations.push_back({ static_cast<uint32_t>(page), static_cast<uint32_t>(entry.size) });
        page += entry.size ? entry.size - 1 : 0;
    }
    for (const auto &[page, name] : mem.page_name_map)
        layout.page_names.emplace_back(page, name);
    return layout;
}

void write_layout(state::Writer &out, const Layout &layout) {
    out.pods(layout.allocator_words);
    out.u64(layout.allocator_max_offset);
    out.u64(layout.allocations.size());
    for (const Allocation &allocation : layout.allocations) {
        out.u32(allocation.first_page);
        out.u32(allocation.page_count);
    }
    out.u64(layout.page_names.size());
    for (const auto &[page, name] : layout.page_names) {
        out.i32(page);
        out.str(name);
    }
}

bool read_layout(state::Reader &in, Layout &layout) {
    layout.allocator_words = in.pods<uint32_t>();
    layout.allocator_max_offset = in.u64();
    const uint64_t count = in.count(8);
    layout.allocations.resize(count);
    for (Allocation &allocation : layout.allocations) {
        allocation.first_page = in.u32();
        allocation.page_count = in.u32();
        if (uint64_t(allocation.first_page) + allocation.page_count > TOTAL_PAGES) {
            in.fail("an allocation of the state is outside the address space");
            return false;
        }
    }
    const uint64_t names = in.count(8);
    for (uint64_t i = 0; i < names && in.ok(); i++) {
        const int page = in.i32();
        layout.page_names.emplace_back(page, in.str());
    }
    return in.ok();
}

void release_read_protections(MemState &mem) {
    const std::lock_guard<std::mutex> lock(mem.protect_mutex);
    for (auto it = mem.protect_tree.begin(); it != mem.protect_tree.end();) {
        if (it->second.perm != MemPerm::None) {
            ++it;
            continue;
        }
        // As for a read: a surface the GPU owns is written back to memory first
        for (auto &[block_addr, block] : it->second.blocks)
            block.callback(it->first, false);
        unprotect_inner(mem, it->first, it->second.size);
        it = mem.protect_tree.erase(it);
    }
}

void read_range(const MemState &mem, Address address, uint32_t size, uint8_t *out) {
    while (size > 0) {
        const uint32_t in_page = std::min<uint32_t>(size, PAGE_SIZE - (address % PAGE_SIZE));
        std::memcpy(out, host_of(mem, address), in_page);
        out += in_page;
        address += in_page;
        size -= in_page;
    }
}

void write_range(MemState &mem, Address address, uint32_t size, const uint8_t *in) {
    while (size > 0) {
        const uint32_t in_page = std::min<uint32_t>(size, PAGE_SIZE - (address % PAGE_SIZE));
        std::memcpy(host_of(mem, address), in, in_page);
        in += in_page;
        address += in_page;
        size -= in_page;
    }
}

bool is_null_allocation(const MemState &mem, const Allocation &allocation) {
    return allocation.first_page == 0;
}

bool apply_layout(MemState &mem, const Layout &layout, std::string &error) {
    const std::lock_guard<std::mutex> lock(mem.generation_mutex);
    if (layout.allocator_words.size() != mem.allocator.words.size()) {
        error = fmt::format("the memory map has {} words, this one {}", layout.allocator_words.size(), mem.allocator.words.size());
        return false;
    }

    // Every protection goes: the trackers start over with the restored memory
    {
        const std::lock_guard<std::mutex> protect_lock(mem.protect_mutex);
        for (auto &[address, segment] : mem.protect_tree)
            unprotect_inner(mem, address, segment.size);
        mem.protect_tree.clear();
    }

    const uint32_t host_page = std::max<uint32_t>(PAGE_SIZE, mem.host_page_size);
    const uint64_t host_pages = (uint64_t(1) << 32) / host_page;
    std::vector<uint8_t> used_now(host_pages, 0);
    std::vector<uint8_t> used_saved(host_pages, 0);
    const auto mark = [&](std::vector<uint8_t> &set, uint64_t first_page, uint64_t page_count) {
        const uint64_t begin = first_page * PAGE_SIZE / host_page;
        const uint64_t end = ((first_page + page_count) * PAGE_SIZE + host_page - 1) / host_page;
        for (uint64_t page = begin; page < end && page < host_pages; page++)
            set[page] = 1;
    };
    for (uint64_t page = 0; page < TOTAL_PAGES; page++) {
        const AllocMemPage &entry = mem.alloc_table[page];
        if (!entry.allocated)
            continue;
        mark(used_now, page, entry.size);
        page += entry.size ? entry.size - 1 : 0;
    }
    for (const Allocation &allocation : layout.allocations)
        mark(used_saved, allocation.first_page, allocation.page_count);

#ifndef _WIN32
    // The null page stays inaccessible, as init() leaves it
    for (uint64_t page = 1; page < host_pages; page++) {
        uint8_t *const host = mem.memory.get() + page * host_page;
        if (used_saved[page]) {
            if (mprotect(host, host_page, PROT_READ | PROT_WRITE) != 0) {
                error = fmt::format("guest page {} could not be made accessible", log_hex(static_cast<uint32_t>(page * host_page)));
                return false;
            }
        } else if (used_now[page]) {
            mprotect(host, host_page, PROT_NONE);
            madvise(host, host_page, MADV_DONTNEED);
        }
    }
#endif
    {
        const std::lock_guard<std::mutex> protect_lock(mem.protected_pages_mutex);
        mem.protected_pages.clear();
    }

    mem.allocator.words = layout.allocator_words;
    mem.allocator.max_offset = layout.allocator_max_offset;
    std::memset(mem.alloc_table.get(), 0, sizeof(AllocMemPage) * TOTAL_PAGES);
    for (const Allocation &allocation : layout.allocations) {
        AllocMemPage &entry = mem.alloc_table[allocation.first_page];
        entry.allocated = 1;
        entry.size = allocation.page_count;
    }
    mem.page_name_map.clear();
    for (const auto &[page, name] : layout.page_names)
        mem.page_name_map.emplace(page, name);
    return true;
}

} // namespace mem_snapshot
