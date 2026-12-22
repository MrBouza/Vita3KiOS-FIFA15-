// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#include <cstddef>

#ifdef __APPLE__
#include <TargetConditionals.h>
#if TARGET_OS_IPHONE
#include <os/proc.h>
#endif
#endif

namespace Hinoki {

/// iOS closes an app that uses more than its share of memory, without a word to the game. True when
/// less than `below` bytes are left until then.
inline bool MemoryBelow(std::size_t below) {
#if defined(__APPLE__) && TARGET_OS_IPHONE
    const std::size_t left = os_proc_available_memory();
    return left != 0 && left < below;
#else
    (void)below;
    return false;
#endif
}

constexpr std::size_t LOW_MEMORY = 320ull * 1024 * 1024;

} // namespace Hinoki
