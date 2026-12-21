// SPDX-License-Identifier: GPL-2.0-or-later
#include "../../vita3k/ios/n3ds/azahar/hinoki/home_menu.h"
#include <cassert>
#include <initializer_list>

int main() {
    constexpr auto act = 0x0004013000003802ULL;
    for (auto low : {0x8202, 0x8F02, 0x9802, 0xA102, 0xA902, 0xB102}) {
        auto menu = 0x0004003000000000ULL | low;
        assert(Hinoki::UseHomeAccountService(menu, act));
        assert(!Hinoki::UseHomeAccountService(menu, 0x0004013000003402ULL));
        assert(!Hinoki::IsHomeMenu(menu + 1));
        assert(!Hinoki::IsHomeMenu(0x0004000000000000ULL | low));
    }
    assert(!Hinoki::IsHomeMenu(0));
    assert(!Hinoki::IsHomeMenu(0x0004003000008F01ULL));
}
