// The processor of 32-bit games (Dynarmic, as patched for the Switch core): ordinary programs with known results and
// their times, and with "random <count> <seed>" random instructions, whose results are printed to be compared
// with those of another version of it.
#include <array>
#include <atomic>
#include <chrono>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <optional>
#include <random>
#include <vector>
#include <sys/mman.h>
#include <dynarmic/interface/A32/a32.h>
#include <dynarmic/interface/A32/config.h>
#include <dynarmic/interface/exclusive_monitor.h>
#include "guest32.inc"
#ifdef HK_PLAIN // the ones of PS Vita (1) and the 3DS (2)
#include <memory>
namespace Common { static unsigned long long hk_cpu_compiled = 1, hk_cpu_us = 0; }
#else
#include "common/hinoki_stats.h"
#endif
using u8 = std::uint8_t; using u16 = std::uint16_t; using u32 = std::uint32_t; using u64 = std::uint64_t;
extern "C" bool HKPoolMode() { return false; }
extern "C" bool HKTake(std::size_t, void**, void**) { return false; }
extern "C" void HKReturn(void*, void*, std::size_t) {}
void AssertFailSoftImpl() { puts("assert"); }
[[noreturn]] void AssertFatalImpl() { puts("fatal"); abort(); }

constexpr u32 Base = 0x200000, Size = 64 << 20;
static u8* memory; static std::vector<u64> table(1 << 20);
struct Machine final : Dynarmic::A32::UserCallbacks {
    Dynarmic::ExclusiveMonitor monitor{1}; std::optional<Dynarmic::A32::Jit> jit; u32 svc = 0; u64 slow = 0; bool unknown = false;
    u8* At(u32 a) { static u8 nothing[64]; return a - Base < Size - 16 ? memory + (a - Base) : (memset(nothing, 0, 64), nothing); }
    template <class T> T R(u32 a) { slow++; T v; memcpy(&v, At(a), sizeof(v)); return v; }
    template <class T> void W(u32 a, T v) { slow++; memcpy(At(a), &v, sizeof(v)); }
    template <class T> bool X(u32 a, T v, T e) { return __atomic_compare_exchange_n((T*)At(a), &e, v, false, 5, 5); }
    std::optional<std::uint32_t> MemoryReadCode(u32 a) override { u32 v; memcpy(&v, At(a), 4); return v; }
    std::uint8_t MemoryRead8(u32 a) override { return R<u8>(a); } std::uint16_t MemoryRead16(u32 a) override { return R<u16>(a); }
    std::uint32_t MemoryRead32(u32 a) override { return R<u32>(a); } std::uint64_t MemoryRead64(u32 a) override { return R<u64>(a); }
    void MemoryWrite8(u32 a, std::uint8_t v) override { W(a, v); } void MemoryWrite16(u32 a, std::uint16_t v) override { W(a, v); }
    void MemoryWrite32(u32 a, std::uint32_t v) override { W(a, v); } void MemoryWrite64(u32 a, std::uint64_t v) override { W(a, v); }
    bool MemoryWriteExclusive8(u32 a, std::uint8_t v, std::uint8_t e) override { return X(a, v, e); } bool MemoryWriteExclusive16(u32 a, std::uint16_t v, std::uint16_t e) override { return X(a, v, e); }
    bool MemoryWriteExclusive32(u32 a, std::uint32_t v, std::uint32_t e) override { return X(a, v, e); } bool MemoryWriteExclusive64(u32 a, std::uint64_t v, std::uint64_t e) override { return X(a, v, e); }
    void ExceptionRaised(u32, Dynarmic::A32::Exception) override { unknown = true; jit->HaltExecution(Dynarmic::HaltReason::UserDefined2); }
    void CallSVC(std::uint32_t n) override { svc = n; jit->HaltExecution(Dynarmic::HaltReason::UserDefined1); }
#ifdef HK_PLAIN
    void InterpreterFallback(u32 pc, std::size_t) override { jit->Regs()[15] = pc; unknown = true; jit->HaltExecution(Dynarmic::HaltReason::UserDefined2); }
#endif
    void AddTicks(u64) override {} u64 GetTicksRemaining() override { return 1 << 20; }
    Machine() {
        Dynarmic::A32::UserConfig c; c.callbacks = this; c.global_monitor = &monitor; c.define_unpredictable_behaviour = true;
        c.page_table = reinterpret_cast<std::array<std::uint8_t*, 1 << 20>*>(table.data());
#ifdef HK_PLAIN
        c.absolute_offset_page_table = HK_PLAIN == 1; c.enable_cycle_counting = HK_PLAIN == 2; c.code_cache_size = 32 << 20;
        c.optimizations = Dynarmic::all_safe_optimizations;
#else
        c.page_table_marked_bit = 63; c.page_table_marked_reads_direct = true; c.absolute_offset_page_table = true;
        c.detect_misaligned_access_via_page_table = 16 | 32 | 64 | 128; c.only_detect_misalignment_via_page_table_on_page_boundary = true;
        c.wall_clock_cntpct = true; c.enable_cycle_counting = false; c.code_cache_size = 32 << 20; c.unsafe_optimizations = !getenv("ACCURATE"); // (that is Compatibility mode)
        using F = Dynarmic::OptimizationFlag; c.optimizations |= F::Unsafe_UnfuseFMA | F::Unsafe_IgnoreStandardFPCRValue | F::Unsafe_InaccurateNaN | F::Unsafe_IgnoreGlobalMonitor;
#endif
        jit.emplace(c);
    }
    u32 Call(u32 pc, u32 a, u32 b) {
        jit->Regs() = {}; jit->Regs()[0] = a; jit->Regs()[1] = b; jit->Regs()[13] = Base + Size - 8192; jit->Regs()[14] = Base + Size - 4096; jit->Regs()[15] = pc; jit->SetCpsr(0x1D0); jit->SetFpscr(0);
        do { jit->ClearExclusiveState(); jit->Run(); if (unknown) { printf("unknown instruction at %x\n", jit->Regs()[15]); exit(1); } } while (svc != 7); svc = 0; return jit->Regs()[0];
    }
};

// How long it takes to make new code: the programs again and again at other places
static int Making(u32 copies) {
    Machine m; for (u32 c = 0; c < copies; c++) memcpy(memory + 0x400000 + c * 0x2000, guest32_code, sizeof(guest32_code));
    const auto a = std::chrono::steady_clock::now(); u32 sum = 0;
    for (u32 c = 0; c < copies; c++) for (u32 k = 0; k < 10; k++) if (k != 1 && k != 3) sum += m.Call(guest32_code[k] + 0x400000 + c * 0x2000, Base + 0x100000, k == 6 ? 3 : 1);
    const double ms = std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - a).count(); const unsigned long long blocks = Common::hk_cpu_compiled;
    printf("making code: %llu blocks in %.1f ms of %.1f ms, %.1f us each (%x)\n", blocks, Common::hk_cpu_us / 1000.0, ms, (double)Common::hk_cpu_us / (double)blocks, sum); return 0;
}

#ifdef HK_PLAIN
#define MARK(entry) entry = 0
#else
#define MARK(entry) entry |= u64{1} << 63
#endif
static int Random(long rounds, unsigned long seed) {
    std::mt19937_64 rng(seed); auto m = std::make_unique<Machine>(); u64 all = 0; long unknown = 0, ran = 0;
    constexpr u32 Data = Base + 0x100000, Code = Base + 0x10000; u32 at = Code;
    for (u32 p = 2; p < 8; p += 3) MARK(table[(Data >> 12) + p]); table[(Data >> 12) + 6] = 0;
    for (long r = 0; r < rounds; r++) {
        if (at > Code + 0xE0000) { at = Code; m->jit->ClearCache(); }
        std::vector<u32> body; const int count = 2 + rng() % 14; const u32 base = 4 + rng() % 3, other = 7 + rng() % 2;
        const auto reg = [&] { return (u32)(rng() % 4 ? rng() % 4 : 9 + rng() % 4); };
        for (int k = 0; k < count; k++) {
            const u32 cond = rng() % 4 ? 14u << 28 : (u32)(rng() % 15) << 28; u32 i = 0; const u32 b = rng() % 3 ? base : other;
            switch (rng() % 12) {
            case 0: case 1: i = cond | (u32)(rng() & 0x01F00FEF) & ~0x10u | reg() << 16 | reg() << 12 | reg(); if ((i >> 23 & 3) == 2) i |= 1 << 20; break; // data processing, register
            case 2: i = cond | 1 << 25 | (u32)(rng() & 0x01F00FFF) | reg() << 16 | reg() << 12; if ((i >> 23 & 3) == 2) i |= 1 << 20; break;
            case 3: i = cond | 0x90 | (u32)(rng() % 2 ? 0x00000000 : 0x00800000) | (u32)(rng() % 4) << 20 | 0 << 16 | 3 << 12 | (1 + (u32)(rng() % 2)) << 8 | 9 + (u32)(rng() % 3); if (i >> 23 & 1) i |= 2 << 16; break; // multiplications
            case 4: case 5: i = cond | 0x05800000 | (u32)(rng() % 2) << 20 | (u32)(rng() % 2) << 22 | b << 16 | reg() << 12 | (u32)(rng() % 512); break; // LDR, STR
            case 6: i = cond | 0x01C000B0 | (u32)(rng() % 2) << 20 | b << 16 | reg() << 12 | (u32)(rng() % 8) << 8 | (u32)(rng() % 16); break; // halfwords
            case 7: i = cond | 0x08800000 | (u32)(rng() % 2) << 20 | b << 16 | (u32)(rng() & 0x1E0F); if (!(i & 0xFFFF)) i |= 1; break; // LDM, STM
            case 8: i = cond | 0x0D800A00 | (u32)(rng() % 2) << 20 | (u32)(rng() % 2) << 8 | b << 16 | (u32)(rng() % 16) << 12 | (u32)(rng() % 60); break; // VLDR, VSTR
            case 9: { static const u32 v[] = {0x0E300A00, 0x0E300A40, 0x0E200A00, 0x0E800A00, 0x0E000A00, 0x0EB10AC0, 0x0EB00AC0, 0x0EB40A40, 0x0EBD0AC0, 0x0EB80AC0}; i = cond | v[rng() % 10] | (u32)(rng() % 16) << 12 | (u32)(rng() % 16); if ((i >> 20 & 15) != 11) i |= (u32)(rng() % 16) << 16; break; } // scalar floats
            case 10: { static const u32 v[] = {0xF2000D40, 0xF2200D40, 0xF3000D50, 0xF2000D50, 0xF2000840, 0xF3000840, 0xF2200840, 0xF2000E40, 0xF3200E40, 0xF2000F40, 0xF2000150, 0xF2000050}; i = v[rng() % 12] | (u32)(rng() % 8) * 2 << 12 | (u32)(rng() % 8) * 2 << 16 | (u32)(rng() % 8) * 2; if (((i >> 8 & 15) == 8 || (i >> 4 & 15) == 5 && !(i >> 8 & 15)) && !(i & 0x100)) i |= (i >> 8 & 15) == 8 ? 2u << 20 : 0; break; } // vectors
            default: i = rng() % 2 ? 0xEEF1FA10 : 0xEEF10A10 | reg() << 12; break; // flags of floats, FPSCR
            }
            body.push_back(i);
        }
        if (rng() % 3 == 0) { const u32 far = 1 + rng() % body.size(); body.insert(body.begin(), (u32)(rng() % 14) << 28 | 0x0A000000 | (far - 1)); } // a jump over some
        body.push_back(0xEF000007); // SVC 7
        for (u32 k = 0; k < body.size(); k++) memcpy(memory + (at - Base) + k * 4, &body[k], 4);
        auto& j = *m->jit; for (int k = 0; k < 13; k++) j.Regs()[k] = rng() % 3 ? (u32)rng() : (u32)(rng() % 40);
        j.Regs()[base] = Data + 0x400 + (rng() % 3 ? (u32)(rng() % 0x6000) & ~3u : (u32)(rng() % 7) * 0x1000 + 0xC00 - (u32)(rng() % 64)); j.Regs()[other] = Data + 0x400 + ((u32)(rng() % 0x6000) & ~7u);
        j.Regs()[13] = Data + 0x4000; j.Regs()[14] = 0; j.Regs()[15] = at; j.SetCpsr(0x1D0 | (u32)(rng() % 16) << 28); j.SetFpscr(rng() % 4 ? 0 : (u32)(rng() % 8) << 22);
        for (int k = 0; k < 64; k++) { const float f = (float)(int)(rng() % 4000) / 7 - 200; const u32 raw = (u32)rng(); const bool plain = rng() % 4 || ((raw >> 23 & 255) == 255 || !(raw >> 23 & 255) ) && getenv("PLAIN"); memcpy(&j.ExtRegs()[k], plain ? (const void*)&f : &raw, 4); }
        for (u32 k = 0; k < 0x8000; k += 8) { const u64 v = rng(); memcpy(memory + (Data - Base) + k, &v, 8); }
        m->svc = 0; m->unknown = false; j.ClearExclusiveState(); while (m->svc != 7 && !m->unknown) j.Run();
        at += (u32)body.size() * 4 + 4;
        if (m->unknown) { unknown++; continue; } ran++;
        u64 h = 0xcbf29ce484222325; const auto add = [&](const void* p, size_t n) { for (size_t k = 0; k < n; k++) h = (h ^ ((const u8*)p)[k]) * 0x100000001b3; };
        add(j.Regs().data(), 64); add(j.ExtRegs().data(), 256); const u32 cpsr = j.Cpsr(), fpscr = j.Fpscr(); add(&cpsr, 4); add(&fpscr, 4); add(memory + (Data - Base), 0x8000); all = (all ^ h) * 0x100000001b3;
        if (getenv("EACH")) { printf("%ld %016llx cpsr %08x fpscr %08x", r, (unsigned long long)h, cpsr, fpscr); for (int k = 0; k < 13; k++) printf(" %x", j.Regs()[k]); printf(" |"); for (u32 i : body) printf(" %08x", i); puts(""); }
    }
    printf("random: %ld programs, %ld for somebody else, all together %016llx\n", ran, unknown, (unsigned long long)all); return 0;
}

int main(int argc, char** argv) {
    setvbuf(stdout, nullptr, _IOLBF, 0);
    memory = (u8*)mmap(nullptr, Size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    for (u32 p = 0; p < Size >> 12; p++) table[(Base >> 12) + p] = ((u64)memory - Base) & ((u64{1} << 56) - 1);
#if defined(HK_PLAIN) && HK_PLAIN == 2
    for (u32 p = 0; p < Size >> 12; p++) table[(Base >> 12) + p] = (u64)memory + p * 4096ull;
#endif
    memcpy(memory, guest32_code, sizeof(guest32_code)); const u32 svc = 0xEF000007; memcpy(memory + Size - 4096, &svc, 4);
    if (argc > 2 && !strcmp(argv[1], "making")) return Making((u32)atoi(argv[2]));
    if (argc > 2 && !strcmp(argv[1], "random")) return Random(atol(argv[2]), argc > 3 ? atol(argv[3]) : 1);
    static const char* names[] = {"whole numbers", "memory", "pointers", "vectors", "physics", "virtual calls", "recursion", "locks", "sorting", "script"};
    static const u32 numbers[] = {
#include "guest32_sizes.inc"
    };
    Machine m; int bad = 0; const int times = argc > 1 ? atoi(argv[1]) : 5;
    for (u32 k = 0; k < sizeof(numbers) / 4; k++) {
        double best = 1e9; u32 got = 0; const u64 slow = m.slow;
        for (int t = 0; t < times; t++) { const auto a = std::chrono::steady_clock::now(); got = m.Call(guest32_code[k], Base + 0x100000, numbers[k]); best = std::min(best, std::chrono::duration<double, std::milli>(std::chrono::steady_clock::now() - a).count()); }
        printf("%-14s %s %9.2f ms, slow accesses %llu\n", names[k], got == guest32_results[k] ? "ok " : "BAD", best, (unsigned long long)(m.slow - slow)); bad += got != guest32_results[k];
    }
    puts(bad ? "BAD" : "all ok"); return bad;
}
