// SPDX-License-Identifier: GPL-3.0-or-later
// Hinoki: every object of the Switch core starts out as zeros on the phone.
//
// A pointer without a first value crashed games at the start, depending on what the memory held before.
// Zeros turn the next mistake of that kind into the case the code already checks for. Big blocks come from
// the system as zeros anyway, small ones cost a few nanoseconds.
#include <cstdlib>
#include <new>

void* operator new(std::size_t size) {
    for (;;) {
        if (void* const memory = std::calloc(1, size ? size : 1)) {
            return memory;
        }
        const std::new_handler handler = std::get_new_handler();
        if (!handler) {
            throw std::bad_alloc();
        }
        handler();
    }
}

void operator delete(void* memory) noexcept {
    std::free(memory);
}

void operator delete(void* memory, std::size_t) noexcept {
    std::free(memory);
}
