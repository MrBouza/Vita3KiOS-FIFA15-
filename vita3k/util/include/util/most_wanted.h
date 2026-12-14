#pragma once

#include <algorithm>
#include <cstdint>
#include <cstring>
#include <string_view>
#include <vector>

namespace most_wanted {
inline bool matches(std::string_view id) {
    return id == "PCSE00089" || id == "PCSB00183";
}

// Bound signed PCM before submitting it. Preserve timing and guest memory
// even for a block of clipped noise while the NGS compressor is missing.
inline void protect_pcm(const void *source, size_t bytes, std::vector<int16_t> &pcm) {
    pcm.resize(bytes / sizeof(int16_t));
    if (pcm.empty())
        return;
    std::memcpy(pcm.data(), source, pcm.size() * sizeof(int16_t));
    size_t clipped = 0;
    for (auto &sample : pcm) {
        clipped += sample >= 32760 || sample <= -32760;
        sample /= 8;
    }
    if (clipped > pcm.size() / 8)
        std::fill(pcm.begin(), pcm.end(), 0);
}
} // namespace most_wanted
