// SPDX-License-Identifier: GPL-3.0-or-later
// Hinoki: handing over between threads without going to sleep in between.
//
// The threads of a game's cores, the graphics thread and the timer wake each other thousands of times a
// second, for work of a few microseconds each. Going to sleep and being woken costs more than that on iOS,
// so whoever waits looks a moment longer first. It learns: where looking does not pay, it stops.
#pragma once
#include <atomic>
#include <chrono>
#include <cstdint>
#if defined(__x86_64__)
#include <immintrin.h>
#endif

namespace Common {

// How long to look, in nanoseconds. The app sets it by the temperature of the phone.
inline std::atomic<std::uint32_t> hk_look_ns{25000};

class HKPatience {
public:
    /// True when `value` is something else than `old` now. Only one thread may use an instance.
    template <typename T>
    bool Changed(const std::atomic<T>& value, const T old) noexcept {
        if (value.load(std::memory_order_acquire) != old) {
            return true;
        }
        const std::uint32_t limit = hk_look_ns.load(std::memory_order_relaxed);
        if (limit == 0 || (score <= -8 && ++skipped % 64 != 0)) {
            return false;
        }
        const auto start = std::chrono::steady_clock::now();
        do {
            for (int i = 0; i < 8; ++i) {
                if (LookOnce(value, old)) {
                    score = score < 8 ? score + 1 : 8;
                    return true;
                }
            }
        } while (std::chrono::steady_clock::now() - start < std::chrono::nanoseconds(limit));
        score = score > -8 ? score - 1 : -8;
        return false;
    }

private:
    template <typename T>
    static bool LookOnce(const std::atomic<T>& value, const T old) noexcept {
#if defined(__aarch64__)
        // The processor rests until the value is written (or its event timer comes, about once a
        // microsecond): this is not a busy loop.
        static_assert(sizeof(T) == 1 || sizeof(T) == 8);
        std::uint64_t seen{};
        if constexpr (sizeof(T) == 1) {
            __asm__ volatile("ldaxrb %w0, %1" : "=r"(seen) : "Q"(*reinterpret_cast<const std::uint8_t*>(&value)));
        } else {
            __asm__ volatile("ldaxr %0, %1" : "=r"(seen) : "Q"(*reinterpret_cast<const std::uint64_t*>(&value)));
        }
        if (seen != static_cast<std::uint64_t>(old)) {
            __asm__ volatile("clrex");
            return true;
        }
        __asm__ volatile("wfe");
#elif defined(__x86_64__)
        _mm_pause();
#endif
        return value.load(std::memory_order_acquire) != old;
    }

    int score = 0;
    unsigned skipped = 0;
};

} // namespace Common
