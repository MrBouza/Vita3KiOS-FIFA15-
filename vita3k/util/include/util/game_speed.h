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

// Game speed (slow motion, fast forward): how fast the game's own time runs. A game is paced by
// several clocks at once (vblank, its thread sleeps, the system clock it reads, its audio output
// blocking), and changing only one of them (vblank, as at first) left most games at full speed. Each
// of those reads the speed here.

#include <algorithm>
#include <atomic>
#include <cstdint>
#include <mutex>

namespace game_speed {

inline std::atomic<int> &percent_storage() {
    static std::atomic<int> v{ 100 };
    return v;
}

inline int percent() {
    return percent_storage().load(std::memory_order_relaxed);
}

// set once the speed was ever not 100%: until then the game's clock is the real one, read without a lock
inline std::atomic<bool> &speed_changed() {
    static std::atomic<bool> v{ false };
    return v;
}

inline void set_percent(int value) {
    const int clamped = std::clamp(value, 10, 400);
    if (clamped != 100)
        speed_changed().store(true, std::memory_order_release);
    percent_storage().store(clamped, std::memory_order_relaxed);
}

// A real duration (a sleep the game asked for) as it passes at this speed
inline uint64_t scale_duration(uint64_t real) {
    const int p = percent();
    return p == 100 ? real : real * 100 / static_cast<uint64_t>(p);
}

// The game's clock from the real one (any unit): it runs at this speed and never goes backwards, also
// when the speed changes (the clock is re-anchored where it stands then)
inline uint64_t clock(uint64_t real) {
    // games read their clock very often, from several threads: no lock while the speed was never changed
    if (!speed_changed().load(std::memory_order_acquire))
        return real;
    static std::mutex mutex;
    static uint64_t anchor_real = 0;
    static uint64_t anchor_game = 0;
    static int anchor_percent = 100;
    static bool anchored = false;
    const int p = percent();
    std::lock_guard lock(mutex);
    if (!anchored) {
        anchored = true;
        anchor_real = anchor_game = real;
        anchor_percent = p;
    }
    if (real < anchor_real)
        return anchor_game;
    if (p != anchor_percent) {
        anchor_game += (real - anchor_real) * static_cast<uint64_t>(anchor_percent) / 100;
        anchor_real = real;
        anchor_percent = p;
    }
    return anchor_game + (real - anchor_real) * static_cast<uint64_t>(p) / 100;
}

} // namespace game_speed
