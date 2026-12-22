// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
// The fast path of the software rasterizer, for the 3DS HOME Menu (see 2r in apply.py).
//
// The reference rasterizer works out every setting again for every pixel. Here a draw's settings are
// prepared once, its triangles are kept until the end of the command list, and then the picture is
// drawn in strips of 16 lines, shared out over a few cores, many pixels per step. A strip gets its
// triangles in the order they were sent, so what overlaps comes out as before. The arithmetic is the
// reference's own; anything not handled here (Prepare() says no) goes through the reference.
#include <algorithm>
#include <array>
#include <atomic>
#include <condition_variable>
#include <cstring>
#include <functional>
#include <memory>
#include <mutex>
#include <thread>
#include <vector>
#ifdef __APPLE__
#include <pthread.h>
#endif
#include "common/hash.h"
#include "common/quaternion.h"
#include "common/vector_math.h"
#include "core/memory.h"
#include "video_core/pica/output_vertex.h"
#include "video_core/pica/pica_core.h"
#include "video_core/renderer_software/sw_lighting.h"
#include "video_core/renderer_software/sw_texturing.h"
#include "video_core/texture/texture_decode.h"

namespace Hinoki {

/// Runs a function on the calling thread and up to three helpers, until all have returned.
class HomeCrew {
public:
    HomeCrew() {
        const unsigned cores = std::max(2u, std::thread::hardware_concurrency());
        const unsigned count = std::min(3u, cores - 1u);
        for (unsigned i = 0; i < count; ++i) {
            threads.emplace_back([this] { Loop(); });
        }
    }
    ~HomeCrew() {
        {
            std::scoped_lock lock{mutex};
            quit = true;
        }
        wake.notify_all();
        for (auto& thread : threads) {
            thread.join();
        }
    }
    void Run(const std::function<void()>& fn) {
        {
            std::scoped_lock lock{mutex};
            job = &fn;
            pending = threads.size();
            ++generation;
        }
        wake.notify_all();
        fn();
        std::unique_lock lock{mutex};
        done.wait(lock, [this] { return pending == 0; });
        job = nullptr;
    }

private:
    void Loop() {
#ifdef __APPLE__
        // The emulation thread waits for this: not on the slow cores
        pthread_set_qos_class_self_np(QOS_CLASS_USER_INTERACTIVE, 0);
        pthread_setname_np("Hinoki HOME");
#endif
        u64 seen = 0;
        std::unique_lock lock{mutex};
        for (;;) {
            wake.wait(lock, [&] { return quit || generation != seen; });
            if (quit) {
                return;
            }
            seen = generation;
            const auto* fn = job;
            lock.unlock();
            (*fn)();
            lock.lock();
            if (--pending == 0) {
                done.notify_one();
            }
        }
    }
    std::mutex mutex;
    std::condition_variable wake, done;
    std::vector<std::thread> threads;
    const std::function<void()>* job = nullptr;
    std::size_t pending = 0;
    u64 generation = 0;
    bool quit = false;
};

class HomeRaster {
    using Tex = Pica::TexturingRegs;
    using Stage = Tex::TevStageConfig;
    using Source = Stage::Source;
    using Op = Stage::Operation;
    using Fb = Pica::FramebufferRegs;
    using Factor = Fb::BlendFactor;
    using Equation = Fb::BlendEquation;
    using Compare = Fb::CompareFunc;
    using Wrap = Tex::TextureConfig::WrapMode;

    static constexpr u32 BATCH = 256; // pixels per step
    static constexpr u32 STRIP = 16;  // lines per piece of work (whole tiles)
    static constexpr std::size_t MAX_TRIANGLES = 16384;
    static constexpr std::size_t MAX_TEXTURE_BYTES = 48u << 20;

    enum Reg : u8 { Primary, Light0, Light1, Tex0, Tex1, Tex2, Previous, Buffer, Constant, Regs };
    using Plane = std::array<u8, BATCH>;
    struct alignas(64) Color {
        std::array<Plane, 4> c;
    };

    struct Texture {
        PAddr addr;
        u32 size, width, height;
        Tex::TextureFormat format;
        u64 hash;
        u64 used;
        u64 checked = 0; // the era its contents were last compared in
        std::vector<u32> texels;
    };

    struct Input {
        Reg reg;
        std::array<u8, 4> channel; // which channel of the source goes to r, g, b (and a in [3])
        bool invert;
    };
    struct Combine {
        std::array<Input, 3> color, alpha;
        Op color_op, alpha_op;
        u8 color_scale, alpha_scale;
        std::array<u8, 4> constant;
        bool uses_constant;
        bool copy; // hands on the previous color
        bool buffer_color, buffer_alpha;
    };
    struct Unit {
        bool enabled = false, projected = false, solid = false;
        u8 uv = 0;
        Wrap wrap_s{}, wrap_t{};
        u32 width = 0, height = 0, solid_color = 0, border = 0;
        std::shared_ptr<Texture> texture;
    };
    struct Draw {
        std::array<Unit, 3> units;
        std::array<Combine, 6> stages;
        std::array<u8, 4> buffer_color;
        bool uses_buffer, uses_primary, lit;
        bool alpha_test;
        Compare alpha_func;
        u8 alpha_ref;
        bool depth_test, depth_write, needs_depth, w_buffer;
        Compare depth_func;
        float depth_scale, depth_offset;
        bool color_write, blend, ordinary, opaque;
        Factor src_rgb, src_a, dst_rgb, dst_a;
        Equation eq_rgb, eq_a;
        std::array<u8, 4> blend_const;
        u32 write_mask;
        Pica::LightingRegs lighting;
        std::shared_ptr<Pica::PicaCore::Lighting> luts;
    };
    struct Target {
        u8* color = nullptr;
        u8* depth = nullptr;
        PAddr color_addr = 0, depth_addr = 0;
        u32 width = 0, height = 0, depth_bytes = 0;
        bool operator==(const Target&) const = default;
    };
    struct Triangle {
        u32 draw;
        s32 x0, x1;       // pixels, end not included
        s32 line0, line1; // framebuffer lines (top down), end not included
        s32 top;          // the line of row 0
        std::array<s32, 3> w0, dx, dy; // edge functions at pixel (x0, row 0) and their steps
        float wsum;
        bool flat;
        std::array<u8, 4> color;
        std::array<float, 3> winv, z;
        std::array<std::array<float, 3>, 4> rgba;
        std::array<std::array<float, 3>, 3> u, v;
        std::array<float, 3> tc0_w;
        std::array<std::array<float, 3>, 4> quat;
        std::array<std::array<float, 3>, 3> view;
    };

public:
    explicit HomeRaster(Memory::MemorySystem& memory_, Pica::PicaCore& pica_)
        : memory{memory_}, pica{pica_}, regs{pica_.regs.internal} {}

    /// The next triangle belongs to another draw
    void NextDraw() {
        prepared = false;
    }

    /// Takes a triangle, counter-clockwise and inside the clipping volume. False: not handled here.
    template <class Vertex, class Position>
    bool Add(const Vertex& v0, const Vertex& v1, const Vertex& v2,
             const std::array<Position, 3>& pos, const std::array<int, 3>& bias, u16 min_x,
             u16 min_y, u16 max_x, u16 max_y) {
        if (!prepared) {
            prepared = true;
            supported = Prepare();
        }
        if (!supported) {
            Finish();
            prepared = true;
            return false;
        }
        const Draw& draw = draws.back();
        Triangle t;
        t.draw = static_cast<u32>(draws.size() - 1);
        t.x0 = min_x >> 4;
        t.x1 = std::min<s32>(max_x >> 4, static_cast<s32>(target.width));
        // Row y of the PICA is line height - y of memory
        const s32 row0 = std::max<s32>(min_y >> 4, 0);
        const s32 row1 = std::min<s32>(max_y >> 4, static_cast<s32>(target.height));
        if (t.x0 >= t.x1 || row0 >= row1) {
            return true;
        }
        t.top = static_cast<s32>(target.height) - 1;
        t.line0 = t.top - (row1 - 1);
        t.line1 = t.top - row0 + 1;
        const auto edge = [&](int k, const Position& a, const Position& b) {
            const s32 ax = a.x, ay = a.y, bx = b.x, by = b.y;
            const s32 x = t.x0 * 16 + 8, y = 8;
            t.w0[k] = bias[k] + (bx - ax) * (y - ay) - (by - ay) * (x - ax);
            t.dx[k] = -(by - ay) * 16;
            t.dy[k] = (bx - ax) * 16;
        };
        edge(0, pos[1], pos[2]);
        edge(1, pos[2], pos[0]);
        edge(2, pos[0], pos[1]);
        t.wsum = static_cast<float>(t.w0[0] + t.w0[1] + t.w0[2]);

        const auto three = [&](auto&& get) {
            return std::array<float, 3>{get(v0).ToFloat32(), get(v1).ToFloat32(),
                                        get(v2).ToFloat32()};
        };
        t.winv = three([](const Vertex& v) { return v.pos.w; });
        t.z = three([](const Vertex& v) { return v.screenpos[2]; });
        t.flat = t.winv[0] == t.winv[1] && t.winv[0] == t.winv[2] && v0.color == v1.color &&
                 v0.color == v2.color;
        if (t.flat) {
            for (u32 i = 0; i < 4; ++i) {
                t.color[i] =
                    static_cast<u8>(std::round((v0.color[i] / v0.pos.w).ToFloat32() * 255));
            }
        } else {
            for (u32 i = 0; i < 4; ++i) {
                t.rgba[i] = three([i](const Vertex& v) { return v.color[i]; });
            }
        }
        t.u[0] = three([](const Vertex& v) { return v.tc0.x; });
        t.v[0] = three([](const Vertex& v) { return v.tc0.y; });
        t.u[1] = three([](const Vertex& v) { return v.tc1.x; });
        t.v[1] = three([](const Vertex& v) { return v.tc1.y; });
        t.u[2] = three([](const Vertex& v) { return v.tc2.x; });
        t.v[2] = three([](const Vertex& v) { return v.tc2.y; });
        t.tc0_w = three([](const Vertex& v) { return v.tc0_w; });
        if (draw.lit) {
            for (u32 i = 0; i < 4; ++i) {
                t.quat[i] = three([i](const Vertex& v) { return v.quat[i]; });
            }
            for (u32 i = 0; i < 3; ++i) {
                t.view[i] = three([i](const Vertex& v) { return v.view[i]; });
            }
        }
        area += static_cast<u64>(t.x1 - t.x0) * static_cast<u64>(t.line1 - t.line0);
        triangles.push_back(t);
        if (triangles.size() >= MAX_TRIANGLES) {
            Finish();
            prepared = false;
        }
        return true;
    }

    /// Draws what is waiting. After this the 3DS's memory holds the picture.
    void Finish() {
        if (!triangles.empty()) {
            const u32 strips = (target.height + STRIP - 1) / STRIP;
            std::atomic<u32> next{0};
            const std::function<void()> work = [&] {
                for (;;) {
                    const u32 strip = next.fetch_add(1, std::memory_order_relaxed);
                    if (strip >= strips) {
                        return;
                    }
                    const s32 from = static_cast<s32>(strip * STRIP);
                    const s32 to = std::min<s32>(from + STRIP, static_cast<s32>(target.height));
                    for (const Triangle& t : triangles) {
                        if (t.line0 < to && t.line1 > from) {
                            Raster(t, std::max(t.line0, from), std::min(t.line1, to));
                        }
                    }
                }
            };
            // A few small triangles are drawn before a helper would be awake
            if (area < 6000) {
                work();
            } else {
                crew.Run(work);
            }
            triangles.clear();
        }
        area = 0;
        draws.clear();
        prepared = false;
        ++era;
    }

private:
    static u32 Div255(u32 x) { // floor(x / 255), for x < 65535
        return (x + 1 + (x >> 8)) >> 8;
    }

    static bool Reads(const Combine& s, Reg reg) {
        if (s.copy) {
            return reg == Previous;
        }
        const auto count = [](Op op) {
            return op == Op::Replace                                                      ? 1
                   : op == Op::Lerp || op == Op::MultiplyThenAdd || op == Op::AddThenMultiply ? 3
                                                                                              : 2;
        };
        for (int i = 0; i < count(s.color_op); ++i) {
            if (s.color[i].reg == reg) {
                return true;
            }
        }
        if (s.color_op != Op::Dot3_RGBA) {
            for (int i = 0; i < count(s.alpha_op); ++i) {
                if (s.alpha[i].reg == reg) {
                    return true;
                }
            }
        }
        return false;
    }

    static bool MapSource(Source source, Reg& reg) {
        switch (source) {
        case Source::PrimaryColor:
            reg = Primary;
            return true;
        case Source::PrimaryFragmentColor:
            reg = Light0;
            return true;
        case Source::SecondaryFragmentColor:
            reg = Light1;
            return true;
        case Source::Texture0:
            reg = Tex0;
            return true;
        case Source::Texture1:
            reg = Tex1;
            return true;
        case Source::Texture2:
            reg = Tex2;
            return true;
        case Source::PreviousBuffer:
            reg = Buffer;
            return true;
        case Source::Constant:
            reg = Constant;
            return true;
        case Source::Previous:
            reg = Previous;
            return true;
        default:
            return false;
        }
    }

    bool PrepareStage(const Stage& stage, u32 index, Combine& s) {
        const auto& input = regs.texturing.tev_combiner_buffer_input;
        s.buffer_color = input.TevStageUpdatesCombinerBufferColor(index);
        s.buffer_alpha = input.TevStageUpdatesCombinerBufferAlpha(index);
        s.copy = index != 0 && (stage.sources_raw & 0x000F000Fu) == 0x000F000Fu &&
                 (stage.modifiers_raw & 0x0000700Fu) == 0 && stage.ops_raw == 0 &&
                 (stage.scales_raw & 0x00030003u) == 0;
        s.uses_constant = false;
        if (s.copy) {
            return true;
        }
        std::array<Source, 3> color_sources = {stage.color_source1, stage.color_source2,
                                               stage.color_source3};
        if (index == 0) {
            for (int i = 0; i < 2; ++i) {
                if (color_sources[i] == Source::Previous) {
                    color_sources[i] = color_sources[2];
                }
            }
        }
        const std::array<Source, 3> alpha_sources = {stage.alpha_source1, stage.alpha_source2,
                                                     stage.alpha_source3};
        const std::array<u32, 3> color_mods = {static_cast<u32>(stage.color_modifier1.Value()),
                                               static_cast<u32>(stage.color_modifier2.Value()),
                                               static_cast<u32>(stage.color_modifier3.Value())};
        const std::array<u32, 3> alpha_mods = {static_cast<u32>(stage.alpha_modifier1.Value()),
                                               static_cast<u32>(stage.alpha_modifier2.Value()),
                                               static_cast<u32>(stage.alpha_modifier3.Value())};
        s.color_op = stage.color_op;
        s.alpha_op = stage.alpha_op;
        if (static_cast<u32>(s.color_op) > static_cast<u32>(Op::AddThenMultiply) ||
            static_cast<u32>(s.alpha_op) > static_cast<u32>(Op::AddThenMultiply) ||
            s.alpha_op == Op::Dot3_RGB || s.alpha_op == Op::Dot3_RGBA) {
            return false;
        }
        for (int i = 0; i < 3; ++i) {
            if (!MapSource(color_sources[i], s.color[i].reg) ||
                !MapSource(alpha_sources[i], s.alpha[i].reg)) {
                return false;
            }
            s.color[i].invert = color_mods[i] & 1;
            switch (color_mods[i] & ~1u) {
            case 0x0:
                s.color[i].channel = {0, 1, 2, 3};
                break;
            case 0x2:
                s.color[i].channel = {3, 3, 3, 3};
                break;
            case 0x4:
                s.color[i].channel = {0, 0, 0, 0};
                break;
            case 0x8:
                s.color[i].channel = {1, 1, 1, 1};
                break;
            case 0xc:
                s.color[i].channel = {2, 2, 2, 2};
                break;
            default:
                return false;
            }
            static constexpr std::array<u8, 4> alpha_channel = {3, 0, 1, 2};
            s.alpha[i].invert = alpha_mods[i] & 1;
            s.alpha[i].channel.fill(alpha_channel[(alpha_mods[i] >> 1) & 3]);
        }
        s.color_scale = static_cast<u8>(stage.GetColorMultiplier());
        s.alpha_scale = static_cast<u8>(stage.GetAlphaMultiplier());
        s.constant = {static_cast<u8>(stage.const_r.Value()), static_cast<u8>(stage.const_g.Value()),
                      static_cast<u8>(stage.const_b.Value()), static_cast<u8>(stage.const_a.Value())};
        s.uses_constant = Reads(s, Constant);
        return true;
    }

    static bool Overlaps(PAddr a, u32 a_size, PAddr b, u32 b_size) {
        return a < b + b_size && b < a + a_size;
    }

    std::shared_ptr<Texture> FindTexture(const Pica::Texture::TextureInfo& info) {
        const u32 size = static_cast<u32>(Pica::Texture::CalculateTileSize(info.format)) *
                         (info.width / 8) * (info.height / 8);
        const auto ref = memory.GetPhysicalRef(info.physical_address);
        if (!ref || ref.GetSize() < size || size == 0) {
            return nullptr;
        }
        // A picture that is still being drawn
        if (!triangles.empty() &&
            (Overlaps(info.physical_address, size, target.color_addr,
                      target.width * target.height * 4) ||
             Overlaps(info.physical_address, size, target.depth_addr,
                      target.width * target.height * target.depth_bytes))) {
            return nullptr;
        }
        const u8* source = ref.GetPtr();
        // Checked since anything was last drawn: nothing can have changed it (the emulated CPU waits
        // while a command list is worked off). Many draws share a texture.
        for (auto& entry : textures) {
            if (entry->checked == era && entry->addr == info.physical_address &&
                entry->width == info.width && entry->height == info.height &&
                entry->format == info.format) {
                entry->used = ++clock;
                return entry;
            }
        }
        const u64 hash = Common::ComputeHash64(source, size);
        ++clock;
        std::shared_ptr<Texture> texture;
        for (auto& entry : textures) {
            if (entry->addr == info.physical_address && entry->width == info.width &&
                entry->height == info.height && entry->format == info.format) {
                entry->used = clock;
                if (entry->hash == hash) {
                    entry->checked = era;
                    return entry;
                }
                if (entry.use_count() == 1) {
                    texture = entry; // its place is used again
                } else {
                    // Triangles that wait still need the old one
                    texture = entry = std::make_shared<Texture>();
                    texture_bytes -= std::size_t{info.width} * info.height * 4;
                }
                break;
            }
        }
        if (!texture) {
            while (texture_bytes > MAX_TEXTURE_BYTES && !textures.empty()) {
                const auto oldest =
                    std::min_element(textures.begin(), textures.end(),
                                     [](const auto& a, const auto& b) { return a->used < b->used; });
                texture_bytes -= (*oldest)->texels.size() * 4;
                textures.erase(oldest);
            }
            texture = textures.emplace_back(std::make_shared<Texture>());
        }
        if (texture->texels.empty()) {
            texture_bytes += std::size_t{info.width} * info.height * 4;
        }
        texture->addr = info.physical_address;
        texture->size = size;
        texture->width = info.width;
        texture->height = info.height;
        texture->format = info.format;
        texture->hash = hash;
        texture->checked = era;
        texture->used = clock;
        texture->texels.resize(std::size_t{info.width} * info.height);
        u32* out = texture->texels.data();
        for (u32 y = 0; y < info.height; ++y) {
            for (u32 x = 0; x < info.width; ++x) {
                const auto c = Pica::Texture::LookupTexture(source, x, y, info);
                *out++ = Pack(c.r(), c.g(), c.b(), c.a());
            }
        }
        return texture;
    }

    static u32 Pack(u32 r, u32 g, u32 b, u32 a) {
        return r | g << 8 | b << 16 | a << 24;
    }

    bool Prepare() {
        const auto& merger = regs.framebuffer.output_merger;
        const auto& buffer = regs.framebuffer.framebuffer;
        const auto& texturing = regs.texturing;
        if (merger.fragment_operation_mode != Fb::FragmentOperationMode::Default ||
            merger.stencil_test.enable || texturing.main_config.texture3_enable ||
            texturing.fog_mode != Tex::FogMode::None ||
            regs.rasterizer.scissor_test.mode == Pica::RasterizerRegs::ScissorMode::Exclude ||
            buffer.color_format != Fb::ColorFormat::RGBA8) {
            return false;
        }
        Target wanted;
        wanted.width = buffer.width;
        wanted.height = buffer.GetHeight();
        wanted.color_addr = buffer.GetColorBufferPhysicalAddress();
        wanted.depth_addr = buffer.GetDepthBufferPhysicalAddress();
        switch (buffer.depth_format) {
        case Fb::DepthFormat::D16:
            wanted.depth_bytes = 2;
            break;
        case Fb::DepthFormat::D24:
            wanted.depth_bytes = 3;
            break;
        case Fb::DepthFormat::D24S8:
            wanted.depth_bytes = 4;
            break;
        default:
            return false;
        }
        const u32 pixels = wanted.width * ((wanted.height + 7u) & ~7u);
        auto color = memory.GetPhysicalRef(wanted.color_addr);
        if (!color || pixels == 0 || color.GetSize() < pixels * 4) {
            return false;
        }
        wanted.color = color.GetPtr();

        auto depth = memory.GetPhysicalRef(wanted.depth_addr);
        if (depth && depth.GetSize() >= pixels * wanted.depth_bytes) {
            wanted.depth = depth.GetPtr();
        }
        if (!triangles.empty() && !(wanted == target)) {
            Restart();
        }
        target = wanted;

        Draw d;
        d.depth_test = merger.depth_test_enable != 0;
        d.depth_func = merger.depth_test_func;
        d.depth_write = buffer.allow_depth_stencil_write != 0 && merger.depth_write_enable;
        d.needs_depth = d.depth_write || d.depth_test;
        if (d.needs_depth && !target.depth) {
            return false;
        }
        d.depth_scale = Pica::f24::FromRaw(regs.rasterizer.viewport_depth_range).ToFloat32();
        d.depth_offset = Pica::f24::FromRaw(regs.rasterizer.viewport_depth_near_plane).ToFloat32();
        d.w_buffer =
            regs.rasterizer.depthmap_enable == Pica::RasterizerRegs::DepthBuffering::WBuffering;
        d.alpha_test = merger.alpha_test.enable && merger.alpha_test.func != Compare::Always;
        d.alpha_func = merger.alpha_test.func;
        d.alpha_ref = static_cast<u8>(merger.alpha_test.ref);

        const auto stages = texturing.GetTevStages();
        d.uses_buffer = d.uses_primary = d.lit = false;
        std::array<bool, 3> sampled{};
        for (u32 i = 0; i < 6; ++i) {
            if (!PrepareStage(stages[i], i, d.stages[i])) {
                return false;
            }
            d.uses_buffer |= Reads(d.stages[i], Buffer);
            d.uses_primary |= Reads(d.stages[i], Primary);
            d.lit |= Reads(d.stages[i], Light0) || Reads(d.stages[i], Light1);
            for (u32 k = 0; k < 3; ++k) {
                sampled[k] |= Reads(d.stages[i], static_cast<Reg>(Tex0 + k));
            }
        }
        d.lit = d.lit && !regs.lighting.disable;
        if (d.lit) {
            sampled = {true, true, true}; // bump and shadow maps
            d.lighting = regs.lighting;
            d.luts = std::make_shared<Pica::PicaCore::Lighting>(pica.lighting);
        }
        const auto& base = texturing.tev_combiner_buffer_color;
        d.buffer_color = {static_cast<u8>(base.r.Value()), static_cast<u8>(base.g.Value()),
                          static_cast<u8>(base.b.Value()), static_cast<u8>(base.a.Value())};

        const auto units = texturing.GetTextures();
        for (u32 i = 0; i < 3; ++i) {
            const auto& config = units[i].config;
            Unit& unit = d.units[i];
            if (!units[i].enabled || !sampled[i]) {
                continue;
            }
            if (config.address == 0) {
                unit.solid = true;
                unit.solid_color = Pack(0, 0, 0, 255);
                continue;
            }
            if (i == 0) {
                if (config.type == Tex::TextureConfig::Disabled) {
                    continue;
                }
                if (config.type == Tex::TextureConfig::Projection2D) {
                    unit.projected = true;
                } else if (config.type != Tex::TextureConfig::Texture2D) {
                    return false;
                }
            }
            if (config.width == 0 || config.height == 0 || config.width % 8 || config.height % 8) {
                return false;
            }
            const auto info = Pica::Texture::TextureInfo::FromPicaRegister(config, units[i].format);
            unit.texture = FindTexture(info);
            if (!unit.texture && !triangles.empty()) {
                Restart();
                unit.texture = FindTexture(info);
            }
            if (!unit.texture) {
                return false;
            }
            unit.enabled = true;
            unit.uv = i == 2 && texturing.main_config.texture2_use_coord1 ? 1 : static_cast<u8>(i);
            unit.wrap_s = config.wrap_s;
            unit.wrap_t = config.wrap_t;
            unit.width = config.width;
            unit.height = config.height;
            unit.border = Pack(config.border_color.r, config.border_color.g, config.border_color.b,
                               config.border_color.a);
        }

        d.color_write = buffer.allow_color_write != 0;
        d.blend = merger.alphablend_enable != 0;
        const auto& blending = merger.alpha_blending;
        d.src_rgb = blending.factor_source_rgb;
        d.src_a = blending.factor_source_a;
        d.dst_rgb = blending.factor_dest_rgb;
        d.dst_a = blending.factor_dest_a;
        d.eq_rgb = blending.blend_equation_rgb;
        d.eq_a = blending.blend_equation_a;
        if (d.blend) {
            for (const Factor f : {d.src_rgb, d.src_a, d.dst_rgb, d.dst_a}) {
                if (static_cast<u32>(f) > static_cast<u32>(Factor::OneMinusConstantAlpha)) {
                    return false;
                }
            }
            for (const Equation e : {d.eq_rgb, d.eq_a}) {
                if (static_cast<u32>(e) > static_cast<u32>(Equation::ReverseSubtract)) {
                    return false;
                }
            }
        } else if (merger.logic_op != Fb::LogicOp::Copy) {
            return false;
        }
        d.ordinary = d.blend && d.src_rgb == Factor::SourceAlpha &&
                     d.src_a == Factor::SourceAlpha && d.dst_rgb == Factor::OneMinusSourceAlpha &&
                     d.dst_a == Factor::OneMinusSourceAlpha && d.eq_rgb == Equation::Add &&
                     d.eq_a == Equation::Add;
        d.blend_const = {static_cast<u8>(merger.blend_const.r.Value()),
                         static_cast<u8>(merger.blend_const.g.Value()),
                         static_cast<u8>(merger.blend_const.b.Value()),
                         static_cast<u8>(merger.blend_const.a.Value())};
        // Pixels in memory are ABGR, lowest byte first
        d.write_mask = (merger.red_enable ? 0xFF000000u : 0u) |
                       (merger.green_enable ? 0x00FF0000u : 0u) |
                       (merger.blue_enable ? 0x0000FF00u : 0u) |
                       (merger.alpha_enable ? 0x000000FFu : 0u);
        d.opaque = !d.blend && d.write_mask == 0xFFFFFFFFu;
        draws.push_back(std::move(d));
        return true;
    }

    /// Draws what waits, in the middle of preparing a draw
    void Restart() {
        Finish();
        prepared = true;
    }

    // ---- drawing ----

    struct Pixels {
        u32 count = 0;
        std::array<u32, BATCH> offset; // in pixels, from the start of the buffer
        alignas(64) std::array<float, BATCH> b0, b1, b2;
    };

    void Raster(const Triangle& t, s32 from, s32 to) const {
        const Draw& draw = draws[t.draw];
        Pixels px;
        for (s32 line = from; line < to; ++line) {
            const s32 row = t.top - line;
            s64 first = 0, last = t.x1 - t.x0; // end not included
            std::array<s32, 3> w;
            for (int k = 0; k < 3; ++k) {
                w[k] = t.w0[k] + t.dy[k] * row;
                const s64 step = t.dx[k];
                if (step == 0) {
                    if (w[k] < 0) {
                        last = 0;
                    }
                } else if (step > 0) {
                    if (w[k] < 0) {
                        first = std::max(first, (-static_cast<s64>(w[k]) + step - 1) / step);
                    }
                } else {
                    last = w[k] < 0 ? 0 : std::min(last, w[k] / -step + 1);
                }
            }
            if (first >= last) {
                continue;
            }
            const u32 l = static_cast<u32>(line);
            const u32 line_offset = (l & ~7u) * target.width + MortonY(l & 7);
            s32 i = static_cast<s32>(first);
            const s32 end = static_cast<s32>(last);
            while (i < end) {
                const u32 n = std::min<u32>(static_cast<u32>(end - i), BATCH - px.count);
                const u32 at = px.count;
                for (u32 k = 0; k < n; ++k) {
                    const s32 x = i + static_cast<s32>(k);
                    px.b0[at + k] = static_cast<float>(w[0] + t.dx[0] * x);
                    px.b1[at + k] = static_cast<float>(w[1] + t.dx[1] * x);
                    px.b2[at + k] = static_cast<float>(w[2] + t.dx[2] * x);
                }
                for (u32 k = 0; k < n; ++k) {
                    const u32 x = static_cast<u32>(t.x0 + i) + k;
                    const u32 m = x & 7;
                    px.offset[at + k] = line_offset + (x & ~7u) * 8 +
                                        ((m & 1) | (m & 2) << 1 | (m & 4) << 2);
                }
                px.count += n;
                i += static_cast<s32>(n);
                if (px.count == BATCH) {
                    Shade(t, draw, px);
                    px.count = 0;
                }
            }
        }
        if (px.count) {
            Shade(t, draw, px);
        }
    }

    static u32 MortonY(u32 y) {
        return (y & 1) << 1 | (y & 2) << 2 | (y & 4) << 3;
    }

    static void Unpack(const u32* in, Color& out, u32 n) {
        u8* __restrict r = out.c[0].data();
        u8* __restrict g = out.c[1].data();
        u8* __restrict b = out.c[2].data();
        u8* __restrict a = out.c[3].data();
        for (u32 i = 0; i < n; ++i) {
            r[i] = static_cast<u8>(in[i]);
            g[i] = static_cast<u8>(in[i] >> 8);
            b[i] = static_cast<u8>(in[i] >> 16);
            a[i] = static_cast<u8>(in[i] >> 24);
        }
    }

    static void Fill(Color& out, const std::array<u8, 4>& color, u32 n) {
        for (u32 c = 0; c < 4; ++c) {
            std::memset(out.c[c].data(), color[c], n);
        }
    }

    static void Sample(const Unit& unit, const float* u, const float* v, u32* out, u32 n) {
        alignas(64) std::array<s32, BATCH> s, t;
        const float width = static_cast<float>(unit.width);
        const float height = static_cast<float>(unit.height);
        for (u32 i = 0; i < n; ++i) {
            s[i] = static_cast<s32>(u[i] * width);
            t[i] = static_cast<s32>(v[i] * height);
        }
        const s32 w = static_cast<s32>(unit.width), h = static_cast<s32>(unit.height);
        const u32* texels = unit.texture->texels.data();
        s32 outside = 0;
        for (u32 i = 0; i < n; ++i) {
            outside |= s[i] | t[i] | (w - 1 - s[i]) | (h - 1 - t[i]);
        }
        if (outside >= 0) { // all inside: every wrap mode agrees
            for (u32 i = 0; i < n; ++i) {
                out[i] = texels[(h - 1 - t[i]) * w + s[i]];
            }
            return;
        }
        for (u32 i = 0; i < n; ++i) {
            bool border = false;
            if (unit.wrap_s == Wrap::ClampToBorder) {
                border = s[i] < 0 || s[i] >= w;
            } else if (unit.wrap_s == Wrap::ClampToBorder2) {
                border = s[i] >= w;
            }
            if (unit.wrap_t == Wrap::ClampToBorder) {
                border |= t[i] < 0 || t[i] >= h;
            } else if (unit.wrap_t == Wrap::ClampToBorder2) {
                border |= t[i] >= h;
            }
            if (border) {
                out[i] = unit.border;
                continue;
            }
            const s32 x = SwRenderer::GetWrappedTexCoord(unit.wrap_s, s[i], unit.width);
            const s32 y = h - 1 - SwRenderer::GetWrappedTexCoord(unit.wrap_t, t[i], unit.height);
            out[i] = texels[y * w + x];
        }
    }

    static const u8* Fetch(const std::array<Color*, Regs>& r, const Input& in, u32 channel,
                           Plane& temp, u32 n) {
        const u8* __restrict from = r[in.reg]->c[in.channel[channel]].data();
        if (!in.invert) {
            return from;
        }
        u8* __restrict to = temp.data();
        for (u32 i = 0; i < n; ++i) {
            to[i] = static_cast<u8>(255 - from[i]);
        }
        return to;
    }

    static void Apply(Op op, const u8* a, const u8* b, const u8* c, u8* __restrict out, u32 n) {
        switch (op) {
        case Op::Replace:
            std::memcpy(out, a, n);
            break;
        case Op::Modulate:
            for (u32 i = 0; i < n; ++i) {
                out[i] = static_cast<u8>(Div255(u32{a[i]} * b[i]));
            }
            break;
        case Op::Add:
            for (u32 i = 0; i < n; ++i) {
                out[i] = static_cast<u8>(std::min(255, a[i] + b[i]));
            }
            break;
        case Op::AddSigned:
            for (u32 i = 0; i < n; ++i) {
                out[i] = static_cast<u8>(std::clamp(a[i] + b[i] - 128, 0, 255));
            }
            break;
        case Op::Lerp:
            for (u32 i = 0; i < n; ++i) {
                out[i] = static_cast<u8>(Div255(u32{a[i]} * c[i] + u32{b[i]} * (255u - c[i])));
            }
            break;
        case Op::Subtract:
            for (u32 i = 0; i < n; ++i) {
                out[i] = static_cast<u8>(std::max(0, a[i] - b[i]));
            }
            break;
        case Op::MultiplyThenAdd:
            for (u32 i = 0; i < n; ++i) {
                out[i] =
                    static_cast<u8>(Div255(std::min(65025u, u32{a[i]} * b[i] + 255u * c[i])));
            }
            break;
        case Op::AddThenMultiply:
            for (u32 i = 0; i < n; ++i) {
                out[i] = static_cast<u8>(Div255(std::min(255u, u32{a[i]} + b[i]) * c[i]));
            }
            break;
        default:
            break;
        }
    }

    static void Scale(u8* __restrict p, u32 factor, u32 n) {
        if (factor == 1) {
            return;
        }
        for (u32 i = 0; i < n; ++i) {
            p[i] = static_cast<u8>(std::min(255u, p[i] * factor));
        }
    }

    static bool Passes(Compare func, u32 value, u32 ref) {
        switch (func) {
        case Compare::Never:
            return false;
        case Compare::Always:
            return true;
        case Compare::Equal:
            return value == ref;
        case Compare::NotEqual:
            return value != ref;
        case Compare::LessThan:
            return value < ref;
        case Compare::LessThanOrEqual:
            return value <= ref;
        case Compare::GreaterThan:
            return value > ref;
        default:
            return value >= ref;
        }
    }

    void Shade(const Triangle& t, const Draw& d, const Pixels& px) const {
        const u32 n = px.count;
        const float* __restrict b0 = px.b0.data();
        const float* __restrict b1 = px.b1.data();
        const float* __restrict b2 = px.b2.data();
        alignas(64) std::array<float, BATCH> inv, depth;
        for (u32 i = 0; i < n; ++i) {
            inv[i] = 1.0f / (t.winv[0] * b0[i] + t.winv[1] * b1[i] + t.winv[2] * b2[i]);
        }
        const auto interpolate = [&](const std::array<float, 3>& a, float* __restrict out) {
            const float a0 = a[0], a1 = a[1], a2 = a[2];
            for (u32 i = 0; i < n; ++i) {
                out[i] = (a0 * b0[i] + a1 * b1[i] + a2 * b2[i]) * inv[i];
            }
        };

        // Sources of the combiner
        Color primary, light0, light1, constant, previous, buffer, next_buffer, scratch;
        std::array<Color, 3> tex;
        if (d.uses_primary) {
            if (t.flat) {
                Fill(primary, t.color, n);
            } else {
                alignas(64) std::array<float, BATCH> value;
                for (u32 c = 0; c < 4; ++c) {
                    interpolate(t.rgba[c], value.data());
                    u8* __restrict out = primary.c[c].data();
                    for (u32 i = 0; i < n; ++i) {
                        // round(): halves go up
                        const float x = value[i] * 255;
                        const s32 whole = static_cast<s32>(x);
                        out[i] = static_cast<u8>(whole + (x - static_cast<float>(whole) >= 0.5f));
                    }
                }
            }
        }
        for (u32 k = 0; k < 3; ++k) {
            const Unit& unit = d.units[k];
            if (unit.solid) {
                Fill(tex[k], {0, 0, 0, 255}, n);
            } else if (unit.enabled) {
                alignas(64) std::array<float, BATCH> u, v;
                alignas(64) std::array<u32, BATCH> texels;
                interpolate(t.u[unit.uv], u.data());
                interpolate(t.v[unit.uv], v.data());
                if (unit.projected) {
                    alignas(64) std::array<float, BATCH> w;
                    interpolate(t.tc0_w, w.data());
                    for (u32 i = 0; i < n; ++i) {
                        u[i] /= w[i];
                        v[i] /= w[i];
                    }
                }
                Sample(unit, u.data(), v.data(), texels.data(), n);
                Unpack(texels.data(), tex[k], n);
            } else {
                Fill(tex[k], {0, 0, 0, 0}, n);
            }
        }
        if (d.lit) {
            Light(t, d, tex, light0, light1, interpolate, n);
        } else {
            Fill(light0, {0, 0, 0, 0}, n);
            Fill(light1, {0, 0, 0, 0}, n);
        }

        // Combiner stages
        Fill(previous, {0, 0, 0, 0}, n);
        if (d.uses_buffer) {
            Fill(buffer, {0, 0, 0, 0}, n);
            Fill(next_buffer, d.buffer_color, n);
        }
        Color* now = &previous;
        Color* spare = &scratch;
        for (const Combine& s : d.stages) {
            if (!s.copy) {
                if (s.uses_constant) {
                    Fill(constant, s.constant, n);
                }
                const std::array<Color*, Regs> r = {&primary, &light0,  &light1,  &tex[0],  &tex[1],
                                                    &tex[2],  now,      &buffer,  &constant};
                Plane ta, tb, tc;
                if (s.color_op == Op::Dot3_RGB || s.color_op == Op::Dot3_RGBA) {
                    std::array<s32, BATCH> sum{};
                    for (u32 c = 0; c < 3; ++c) {
                        const u8* a = Fetch(r, s.color[0], c, ta, n);
                        const u8* b = Fetch(r, s.color[1], c, tb, n);
                        for (u32 i = 0; i < n; ++i) {
                            sum[i] += ((a[i] * 2 - 255) * (b[i] * 2 - 255) + 128) / 256;
                        }
                    }
                    for (u32 i = 0; i < n; ++i) {
                        const u8 value = static_cast<u8>(std::clamp(sum[i], 0, 255));
                        spare->c[0][i] = spare->c[1][i] = spare->c[2][i] = value;
                    }
                    if (s.color_op == Op::Dot3_RGBA) {
                        spare->c[3] = spare->c[0];
                    }
                } else {
                    for (u32 c = 0; c < 3; ++c) {
                        Apply(s.color_op, Fetch(r, s.color[0], c, ta, n),
                              Fetch(r, s.color[1], c, tb, n), Fetch(r, s.color[2], c, tc, n),
                              spare->c[c].data(), n);
                    }
                }
                if (s.color_op != Op::Dot3_RGBA) {
                    Apply(s.alpha_op, Fetch(r, s.alpha[0], 3, ta, n),
                          Fetch(r, s.alpha[1], 3, tb, n), Fetch(r, s.alpha[2], 3, tc, n),
                          spare->c[3].data(), n);
                }
                for (u32 c = 0; c < 3; ++c) {
                    Scale(spare->c[c].data(), s.color_scale, n);
                }
                Scale(spare->c[3].data(), s.alpha_scale, n);
                std::swap(now, spare);
            }
            if (d.uses_buffer) {
                buffer = next_buffer;
                if (s.buffer_color) {
                    for (u32 c = 0; c < 3; ++c) {
                        next_buffer.c[c] = now->c[c];
                    }
                }
                if (s.buffer_alpha) {
                    next_buffer.c[3] = now->c[3];
                }
            }
        }
        const Color& result = *now;

        // Which pixels stay
        alignas(64) std::array<u32, BATCH> keep;
        bool all = true;
        if (d.alpha_test) {
            u32 kept = 0;
            for (u32 i = 0; i < n; ++i) {
                keep[i] = Passes(d.alpha_func, result.c[3][i], d.alpha_ref) ? 0xFFFFFFFFu : 0u;
                kept += keep[i] & 1;
            }
            if (kept == 0) {
                return;
            }
            all = kept == n;
        }
        if (d.needs_depth) {
            for (u32 i = 0; i < n; ++i) {
                float z = (t.z[0] * b0[i] + t.z[1] * b1[i] + t.z[2] * b2[i]) / t.wsum;
                z = z * d.depth_scale + d.depth_offset;
                if (d.w_buffer) {
                    z *= inv[i] * t.wsum;
                }
                depth[i] = std::min(std::max(z, 0.0f), 1.0f);
            }
            if (!d.alpha_test) {
                std::fill_n(keep.begin(), n, 0xFFFFFFFFu);
            }
            const u32 bytes = target.depth_bytes;
            const float range = bytes == 2 ? 65535.0f : 16777215.0f;
            for (u32 i = 0; i < n; ++i) {
                if (!keep[i]) {
                    continue;
                }
                const u32 z = static_cast<u32>(depth[i] * range);
                u8* at = target.depth + px.offset[i] * bytes;
                if (d.depth_test) {
                    const u32 ref = bytes == 2 ? u32{at[0]} | u32{at[1]} << 8
                                               : u32{at[0]} | u32{at[1]} << 8 | u32{at[2]} << 16;
                    if (!Passes(d.depth_func, z, ref)) {
                        keep[i] = 0;
                        all = false;
                        continue;
                    }
                }
                if (d.depth_write) {
                    at[0] = static_cast<u8>(z);
                    at[1] = static_cast<u8>(z >> 8);
                    if (bytes != 2) {
                        at[2] = static_cast<u8>(z >> 16);
                    }
                }
            }
        }
        if (!d.color_write) {
            return;
        }

        u32* const color = reinterpret_cast<u32*>(target.color);
        const u8* r = result.c[0].data();
        const u8* g = result.c[1].data();
        const u8* b = result.c[2].data();
        const u8* a = result.c[3].data();
        alignas(64) std::array<u32, BATCH> out;
        if (d.opaque) {
            for (u32 i = 0; i < n; ++i) {
                out[i] = u32{a[i]} | u32{b[i]} << 8 | u32{g[i]} << 16 | u32{r[i]} << 24;
            }
        } else {
            alignas(64) std::array<u32, BATCH> dest;
            if (d.ordinary) {
                // Nothing to do where all of it is clear, a common case around icons
                u32 any = 0;
                for (u32 i = 0; i < n; ++i) {
                    any |= a[i];
                }
                if (any == 0) {
                    return;
                }
            }
            for (u32 i = 0; i < n; ++i) {
                dest[i] = color[px.offset[i]];
            }
            Color dst;
            for (u32 i = 0; i < n; ++i) {
                dst.c[3][i] = static_cast<u8>(dest[i]);
                dst.c[2][i] = static_cast<u8>(dest[i] >> 8);
                dst.c[1][i] = static_cast<u8>(dest[i] >> 16);
                dst.c[0][i] = static_cast<u8>(dest[i] >> 24);
            }
            Color mixed;
            for (u32 c = 0; c < 4; ++c) {
                u8* __restrict to = mixed.c[c].data();
                const u8* s = result.c[c].data();
                const u8* q = dst.c[c].data();
                if (!d.blend) {
                    std::memcpy(to, s, n);
                } else if (d.ordinary) {
                    for (u32 i = 0; i < n; ++i) {
                        to[i] = static_cast<u8>(
                            Div255(u32{s[i]} * a[i] + u32{q[i]} * (255u - a[i])));
                    }
                } else {
                    Plane fs, fd;
                    Weigh(c == 3 ? d.src_a : d.src_rgb, c, d, result, dst, fs, n);
                    Weigh(c == 3 ? d.dst_a : d.dst_rgb, c, d, result, dst, fd, n);
                    switch (c == 3 ? d.eq_a : d.eq_rgb) {
                    case Equation::Subtract:
                        for (u32 i = 0; i < n; ++i) {
                            to[i] = static_cast<u8>(
                                Div255(static_cast<u32>(std::max(0, s[i] * fs[i] - q[i] * fd[i]))));
                        }
                        break;
                    case Equation::ReverseSubtract:
                        for (u32 i = 0; i < n; ++i) {
                            to[i] = static_cast<u8>(
                                Div255(static_cast<u32>(std::max(0, q[i] * fd[i] - s[i] * fs[i]))));
                        }
                        break;
                    default:
                        for (u32 i = 0; i < n; ++i) {
                            to[i] = static_cast<u8>(Div255(
                                std::min(65025u, u32{s[i]} * fs[i] + u32{q[i]} * fd[i])));
                        }
                        break;
                    }
                }
            }
            for (u32 i = 0; i < n; ++i) {
                const u32 value = u32{mixed.c[3][i]} | u32{mixed.c[2][i]} << 8 |
                                  u32{mixed.c[1][i]} << 16 | u32{mixed.c[0][i]} << 24;
                out[i] = (value & d.write_mask) | (dest[i] & ~d.write_mask);
            }
        }
        if (all) {
            for (u32 i = 0; i < n; ++i) {
                color[px.offset[i]] = out[i];
            }
        } else {
            for (u32 i = 0; i < n; ++i) {
                if (keep[i]) {
                    color[px.offset[i]] = out[i];
                }
            }
        }
    }

    static void Weigh(Factor factor, u32 c, const Draw& d, const Color& src, const Color& dst,
                      Plane& out, u32 n) {
        const u32 f = static_cast<u32>(factor);
        const auto from = [&](const u8* __restrict in) {
            u8* __restrict to = out.data();
            const u8 flip = f & 1 ? 255 : 0; // 255 - x
            for (u32 i = 0; i < n; ++i) {
                to[i] = in[i] ^ flip;
            }
        };
        switch (factor) {
        case Factor::Zero:
            std::memset(out.data(), 0, n);
            break;
        case Factor::One:
            std::memset(out.data(), 255, n);
            break;
        case Factor::SourceColor:
        case Factor::OneMinusSourceColor:
            from(src.c[c].data());
            break;
        case Factor::DestColor:
        case Factor::OneMinusDestColor:
            from(dst.c[c].data());
            break;
        case Factor::SourceAlpha:
        case Factor::OneMinusSourceAlpha:
            from(src.c[3].data());
            break;
        case Factor::DestAlpha:
        case Factor::OneMinusDestAlpha:
            from(dst.c[3].data());
            break;
        default: {
            const u8 value = d.blend_const[f >= 12 ? 3 : c];
            std::memset(out.data(), f & 1 ? 255 - value : value, n);
            break;
        }
        }
    }

    template <class Interpolate>
    static void Light(const Triangle& t, const Draw& d, const std::array<Color, 3>& tex,
                      Color& light0, Color& light1, const Interpolate& interpolate, u32 n) {
        std::array<std::array<float, BATCH>, 4> q;
        std::array<std::array<float, BATCH>, 3> view;
        for (u32 i = 0; i < 4; ++i) {
            interpolate(t.quat[i], q[i].data());
        }
        for (u32 i = 0; i < 3; ++i) {
            interpolate(t.view[i], view[i].data());
        }
        std::array<Common::Vec4<u8>, 4> colors{};
        for (u32 i = 0; i < n; ++i) {
            const auto normquat =
                Common::Quaternion<f32>{{q[0][i], q[1][i], q[2][i]}, q[3][i]}.Normalized();
            for (u32 k = 0; k < 3; ++k) {
                colors[k] = {tex[k].c[0][i], tex[k].c[1][i], tex[k].c[2][i], tex[k].c[3][i]};
            }
            const auto [first, second] = SwRenderer::ComputeFragmentsColors(
                d.lighting, *d.luts, normquat, {view[0][i], view[1][i], view[2][i]}, colors);
            for (u32 c = 0; c < 4; ++c) {
                light0.c[c][i] = first[c];
                light1.c[c][i] = second[c];
            }
        }
    }

    Memory::MemorySystem& memory;
    Pica::PicaCore& pica;
    Pica::RegsInternal& regs;
    bool prepared = false, supported = false;
    Target target;
    std::vector<Draw> draws;
    std::vector<Triangle> triangles;
    u64 area = 0;
    std::vector<std::shared_ptr<Texture>> textures;
    std::size_t texture_bytes = 0;
    u64 clock = 0;
    u64 era = 1; // counts up whenever something was drawn or a command list ended
    HomeCrew crew;
};

} // namespace Hinoki
