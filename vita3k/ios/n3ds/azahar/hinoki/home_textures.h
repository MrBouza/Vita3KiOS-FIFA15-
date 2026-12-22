// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <atomic>
#include <unordered_map>
#include "common/hash.h"
#include "common/logging/log.h"
#include "core/memory.h"
#include "video_core/pica/regs_internal.h"
#include "video_core/rasterizer_interface.h"
#include "video_core/texture/texture_decode.h"

// HOME Menu on Vulkan only. The renderers keep textures until the emulated CPU writes to their memory, which
// is noticed through the page tables. HOME shares memory with system modules that run as programs of
// their own, and streams its icons, fonts and backgrounds through the same few buffers: one write
// missed there shows an old image in the place of a new one. So the memory of every texture HOME
// draws with is compared with what it was at its last use, and reloaded when it changed.
namespace Hinoki {
class HomeTextures {
    struct Seen {
        u64 hash;
        u32 draw;
    };
    std::unordered_map<u64, Seen> seen;
    u32 draw = 0, reloads = 0;

public:
    std::atomic<bool> armed{ false };

    void Begin() {
        seen.clear();
        draw = reloads = 0;
    }

    void Check(const Pica::RegsInternal &regs, Memory::MemorySystem &memory, VideoCore::RasterizerInterface &rasterizer) {
        ++draw;
        for (const auto &unit : regs.texturing.GetTextures()) {
            if (!unit.enabled)
                continue;
            auto info = Pica::Texture::TextureInfo::FromPicaRegister(unit.config, unit.format);
            // Textures in video memory are drawn by the GPU itself
            if (info.physical_address < Memory::FCRAM_PADDR || info.physical_address >= Memory::FCRAM_N3DS_PADDR_END)
                continue;
            const u32 size = static_cast<u32>(info.stride) * (info.height / 8);
            if (size == 0 || size > 1024 * 1024 * 4)
                continue;
            const MemoryRef source = memory.GetPhysicalRef(info.physical_address);
            if (!source.GetPtr() || source.GetSize() < size)
                continue;
            const u64 hash = Common::ComputeHash64(source.GetPtr(), size);
            const u64 key = (static_cast<u64>(info.physical_address) << 32) | size;
            const auto [it, first] = seen.try_emplace(key, Seen{ hash, draw });
            if (!first && it->second.hash != hash) {
                // (flushed first, so nothing the GPU drew next to it is lost)
                rasterizer.FlushRegion(info.physical_address, size);
                rasterizer.InvalidateRegion(info.physical_address, size);
                it->second.hash = Common::ComputeHash64(source.GetPtr(), size);
                if (++reloads == 1 || reloads % 500 == 0)
                    LOG_INFO(Render, "HOME textures: {} reloaded after their memory changed", reloads);
            }
            it->second.draw = draw;
        }
        if (seen.size() > 4096)
            std::erase_if(seen, [this](const auto &entry) { return draw - entry.second.draw > 20000; });
    }
};
inline HomeTextures home_textures;
} // namespace Hinoki
