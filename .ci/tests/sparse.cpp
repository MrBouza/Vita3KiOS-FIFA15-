// SPDX-License-Identifier: GPL-3.0-or-later
#include "../eden/Sparse.h"
#include <algorithm>
#include <cassert>
#include <random>
#include <vector>

int main() {
    std::mt19937 rng(566);
    constexpr size_t length = 512 * 1024;
    constexpr size_t loan = 128 * 1024;
    unsigned calls = 0;
    for (int i = 0; i < 2048; ++i) {
        std::vector<unsigned char> a(length, 0xb7), b(a);
        size_t off = rng() % length, n = rng() % (length-off+1);
        size_t shared = i & 1 ? loan : 0, page = i & 2 ? 4096 : 16384;
        unsigned fill = i % 5 ? 0 : 0xff;
        std::memset(b.data()+off,fill,n);
        Hinoki::Clear(a.data(),off,n,fill,loan,shared,page,[&](auto* p, size_t bytes) {
            const auto start = static_cast<size_t>(p-a.data());
            assert(start%page == 0 && bytes%page == 0 && fill == 0);
            assert(!shared || start >= loan+shared || start+bytes <= loan);
            assert(start >= off && start+bytes <= off+n);
            ++calls;
            if (i%3==0) return false;
            std::memset(p,0,bytes);
            return true;
        }, [&](auto* p, size_t bytes) {
            // Only lent memory inside the range asked for
            const auto start = static_cast<size_t>(p-a.data());
            assert(shared && start >= loan && start+bytes <= loan+shared);
            assert(start >= off && start+bytes <= off+n);
            std::memset(p,0,bytes);
        });
        assert(a == b);
    }
    assert(calls > 100);
}
