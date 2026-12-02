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

// Controller stick dead zones (iOS: Settings › Controls › Sticks), set by the frontend and read by the
// controller code on every input read.

#include <algorithm>
#include <atomic>
#include <cmath>

namespace stick_zones {

struct Zones {
    std::atomic<float> left_dead{ 0.0f };
    std::atomic<float> right_dead{ 0.0f };
    std::atomic<float> full_push{ 1.0f };
};

inline Zones &zones() {
    static Zones z;
    return z;
}

// A stick position (each axis -1..1) with a round dead zone: nothing inside it, then the rest of the
// travel spread from zero to a full push at full_push, direction kept
inline void apply(float &x, float &y, float dead, float full_push) {
    const float length = std::sqrt(x * x + y * y);
    if (length <= 0.0001f || length <= dead) {
        x = 0.0f;
        y = 0.0f;
        return;
    }
    if (dead <= 0.0f && full_push >= 1.0f)
        return;
    const float span = std::max(full_push - dead, 0.05f);
    const float out = std::min((length - dead) / span, 1.0f);
    x = x / length * out;
    y = y / length * out;
}

} // namespace stick_zones
