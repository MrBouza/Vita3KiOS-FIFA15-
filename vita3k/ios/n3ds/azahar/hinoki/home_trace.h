// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cmath>
#include <cstring>
#include <fstream>
#include <memory>
#include <set>
#include <string>
#include <fmt/format.h>
#include "common/file_util.h"
#include "common/logging/log.h"
#include "core/memory.h"
#include "video_core/pica/output_vertex.h"
#include "video_core/pica/regs_internal.h"
#include "video_core/pica/shader_setup.h"
#include "video_core/pica/shader_unit.h"
#include "video_core/pica/vertex_loader.h"
#include "video_core/shader/shader.h"
#include "video_core/shader/shader_interpreter.h"

// HOME Menu only: a short record of what the menu asks the 3DS GPU to draw, for finding out why it
// draws wrong. Twice a session it notes 80 draws (registers, constants, the first vertices) and runs
// their vertices through both CPU shader engines. Numbers only: no textures, text or account data.
// The file is log/home_draws.txt in the 3DS user folder.
namespace Hinoki {
inline std::atomic<bool> home_trace_armed{false};

class HomeTrace {
    static constexpr int kDraws = 80;
    static constexpr double kStarts[2] = {12.0, 35.0};
    std::ofstream out;
    std::chrono::steady_clock::time_point start;
    std::set<u64> programs;
    Pica::Uniforms last{};
    int window = 0, left = 0, differing = 0;

    static std::string Vec(const Common::Vec4<Pica::f24>& v) {
        return fmt::format("{:.5g},{:.5g},{:.5g},{:.5g}", v.x.ToFloat32(), v.y.ToFloat32(),
                           v.z.ToFloat32(), v.w.ToFloat32());
    }
    static bool Near(float a, float b) {
        if (std::isnan(a) || std::isnan(b))
            return std::isnan(a) == std::isnan(b);
        return std::abs(a - b) <= 1e-3f * std::max({1.0f, std::abs(a), std::abs(b)});
    }

public:
    void Begin() {
        out.close();
        out.open(FileUtil::GetUserPath(FileUtil::UserPath::LogDir) + "home_draws.txt",
                 std::ios::trunc);
        start = std::chrono::steady_clock::now();
        programs.clear();
        window = left = differing = 0;
    }

    void Draw(const Pica::RegsInternal& regs, const Pica::ShaderSetup& source,
              Pica::AttributeBuffer& defaults, Memory::MemorySystem& memory,
              Pica::ShaderEngine& engine, bool indexed, bool accelerate) {
        if (left == 0) {
            if (window >= 2)
                return;
            const std::chrono::duration<double> age = std::chrono::steady_clock::now() - start;
            if (age.count() < kStarts[window])
                return;
            left = kDraws;
            last = {};
            out << fmt::format("\n===== window {} at {:.1f}s\n", window, age.count());
        }
        const auto& pipe = regs.pipeline;
        const auto& attrs = pipe.vertex_attributes;
        auto setup = std::make_unique<Pica::ShaderSetup>(source);
        const u64 program = setup->GetProgramCodeHash() ^ (setup->GetSwizzleDataHash() * 3);
        const u32 count = pipe.num_vertices;

        out << fmt::format("\n#{} program {:016x} entry {:#x} gs {} topology {} vertices {} first {} "
                           "indexed {} gpu {}\n",
                           kDraws - left, program, regs.vs.main_offset.Value(),
                           static_cast<u32>(pipe.use_gs.Value()),
                           static_cast<u32>(pipe.triangle_topology.Value()), count,
                           pipe.vertex_offset, indexed, accelerate);
        // Every register the draw depends on: framebuffer, viewport, textures, vertex formats, inputs
        const auto registers = [&](const char* name, u32 from, u32 to) {
            out << name;
            for (u32 i = from; i < to; ++i)
                out << fmt::format(" {:x}", regs.reg_array[i]);
            out << '\n';
        };
        registers("raster40", 0x40, 0x70);
        registers("tex80", 0x80, 0xB8);
        registers("fb100", 0x100, 0x120);
        registers("pipe200", 0x200, 0x260);
        registers("vs2b0", 0x2B0, 0x2C1);

        if (programs.insert(program).second) {
            out << "code";
            for (u32 i = 0; i < setup->GetBiggestProgramSize(); ++i)
                out << fmt::format(" {:x}", setup->GetProgramCode()[i]);
            out << "\nswizzle";
            for (u32 i = 0; i < setup->GetBiggestSwizzleSize(); ++i)
                out << fmt::format(" {:x}", setup->GetSwizzleData()[i]);
            out << '\n';
        }
        // Constants that changed since the previous draw
        for (u32 i = 0; i < setup->uniforms.f.size(); ++i) {
            if (std::memcmp(&last.f[i], &setup->uniforms.f[i], sizeof(last.f[i])) != 0)
                out << fmt::format("c{}={} ", i, Vec(setup->uniforms.f[i]));
        }
        last = setup->uniforms;
        out << "\nb";
        for (const bool b : setup->uniforms.b)
            out << (b ? '1' : '0');
        for (const auto& i : setup->uniforms.i)
            out << fmt::format(" i{},{},{},{}", i.x, i.y, i.z, i.w);
        out << '\n';

        // The same vertices through the interpreter and the shader JIT
        const PAddr base = attrs.GetPhysicalBaseAddress();
        const u8* indices = memory.GetPhysicalPointer(base + pipe.index_array.offset);
        if (indices != nullptr) {
            const bool wide = pipe.index_array.format != 0;
            const Pica::VertexLoader loader(memory, pipe);
            Pica::Shader::InterpreterEngine interpreter;
            auto jit_setup = std::make_unique<Pica::ShaderSetup>(source);
            interpreter.SetupBatch(*setup, regs.vs.main_offset);
            engine.SetupBatch(*jit_setup, regs.vs.main_offset);
            u32 bad = 0;
            for (u32 n = 0; n < std::min(count, 48u); ++n) {
                u32 vertex = n + pipe.vertex_offset;
                if (indexed) {
                    u16 index = indices[n];
                    if (wide)
                        std::memcpy(&index, indices + n * 2, 2);
                    vertex = index;
                }
                Pica::AttributeBuffer input{}, a{}, b{};
                loader.LoadVertex(base, n, vertex, input, defaults);
                Pica::ShaderUnit ua, ub;
                ua.LoadInput(regs.vs, input);
                ub.LoadInput(regs.vs, input);
                interpreter.Run(*setup, ua);
                engine.Run(*jit_setup, ub);
                ua.WriteOutput(regs.vs, a);
                ub.WriteOutput(regs.vs, b);
                const Pica::OutputVertex va(regs.rasterizer, a), vb(regs.rasterizer, b);
                bool same = Near(va.tc0.x.ToFloat32(), vb.tc0.x.ToFloat32()) &&
                            Near(va.tc0.y.ToFloat32(), vb.tc0.y.ToFloat32());
                for (int k = 0; k < 4; ++k)
                    same = same && Near(va.pos[k].ToFloat32(), vb.pos[k].ToFloat32());
                bad += !same;
                if (n < 6 || (!same && bad < 4)) {
                    out << fmt::format("v{} index {} in", n, vertex);
                    for (u32 k = 0; k < std::min<u32>(attrs.GetNumTotalAttributes(), 6); ++k)
                        out << " [" << Vec(input[k]) << "]";
                    out << fmt::format(" pos {} uv {:.5g},{:.5g}", Vec(va.pos), va.tc0.x.ToFloat32(),
                                       va.tc0.y.ToFloat32());
                    if (!same) {
                        out << fmt::format(" JIT pos {} uv {:.5g},{:.5g}", Vec(vb.pos),
                                           vb.tc0.x.ToFloat32(), vb.tc0.y.ToFloat32());
                    }
                    out << '\n';
                }
            }
            if (bad != 0) {
                out << fmt::format("DIFFERENT {} vertices\n", bad);
                ++differing;
            }
        }
        if (--left == 0) {
            ++window;
            out.flush();
            LOG_INFO(Render, "HINOKI: HOME draw record {} of 2 written, {} draws differ between the "
                             "two CPU shader engines",
                     window, differing);
        }
    }
};
inline HomeTrace home_trace;
} // namespace Hinoki
