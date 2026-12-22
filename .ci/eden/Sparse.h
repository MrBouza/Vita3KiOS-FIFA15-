// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <cstddef>
#include <cstring>

namespace Hinoki {
// Only replace complete anonymous host pages. Preserve the helper mapping,
// nonzero fill patterns and both partial host pages byte for byte.
template <typename Reset, typename Lent>
void Clear(unsigned char* base, size_t offset, size_t size, unsigned value,
           size_t loanStart, size_t shared, size_t page, Reset fresh,
           Lent clearLent) {
    if (value || size < 65536 || !page) {
        std::memset(base + offset, value, size);
        return;
    }
    auto clearPrivate = [&](size_t begin, size_t end) {
        const auto first = (begin + page - 1) / page * page;
        const auto last = end / page * page;
        if (last > first && last - first >= 65536 && fresh(base + first, last - first)) {
            if (first > begin) std::memset(base + begin, 0, first - begin);
            if (end > last) std::memset(base + last, 0, end - last);
        } else {
            std::memset(base + begin, 0, end - begin);
        }
    };
    const auto end = offset + size;
    const auto loanEnd = loanStart + shared;
    if (!shared || end <= loanStart || offset >= loanEnd) {
        clearPrivate(offset, end);
        return;
    }
    if (offset < loanStart) clearPrivate(offset, loanStart);
    if (end > loanEnd) clearPrivate(loanEnd, end);
    const auto first = offset > loanStart ? offset : loanStart;
    clearLent(base + first, (end < loanEnd ? end : loanEnd) - first);
}
}
