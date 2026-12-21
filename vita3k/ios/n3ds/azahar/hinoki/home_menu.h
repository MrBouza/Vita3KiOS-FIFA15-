// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <cstdint>

namespace Hinoki {
// The primary HOME applets in Azahar's APT table, excluding other system applets.
constexpr bool IsHomeMenu(std::uint64_t id) {
    switch (id) {
    case 0x0004003000008202ULL:
    case 0x0004003000008F02ULL:
    case 0x0004003000009802ULL:
    case 0x000400300000A102ULL:
    case 0x000400300000A902ULL:
    case 0x000400300000B102ULL:
        return true;
    default:
        return false;
    }
}

constexpr bool UseHomeAccountService(std::uint64_t app, std::uint64_t module) {
    return IsHomeMenu(app) && module == 0x0004013000003802ULL;
}
} // namespace Hinoki
