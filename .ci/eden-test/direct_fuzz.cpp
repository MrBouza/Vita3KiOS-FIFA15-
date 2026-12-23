// Runs random instructions as they are and through DirectJit, and compares everything they can change.
#include "../eden/direct_jit.h"
#include <csetjmp>
#include <csignal>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <string>
#include <random>
#include <sys/mman.h>
#ifdef __APPLE__
#include <libkern/OSCacheControl.h>
#include <pthread.h>
#endif
using namespace Hinoki;
using u32 = std::uint32_t; using u64 = std::uint64_t; using u8 = std::uint8_t;

constexpr u64 Data = 0x7200000000, DataSize = 0x8000, Code = 0x7300000000;
static u8* native_data; static u8* guest_data; static u32* native_code; static u32 guest_code[4096]; static size_t guest_words;
static std::vector<u8> cached(8); // pages only the slow path may touch

static sigjmp_buf back; static volatile int got;

struct Callbacks : DirectCallbacks {
    std::optional<u32> ReadCode(u64 a) override { const u64 k = (a - Code) / 4; return a >= Code && k < guest_words ? std::optional<u32>(guest_code[k]) : std::nullopt; }
    u8* At(u64 a, size_t n) { if (a < Data || a + n > Data + DataSize) { printf("bad address %llx\n", (long long)a); siglongjmp(back, 1); } return guest_data + (a - Data); }
    void Read(u64 a, void* d, size_t n) override { memcpy(d, At(a, n), n); }
    void Write(u64 a, const void* d, size_t n) override { memcpy(At(a, n), d, n); }
    bool Swap(u64 a, const void* e, const void* d, size_t n) override { if (memcmp(At(a, n), e, n)) return false; memcpy(At(a, n), d, n); return true; }
    u64 Ticks() override { return 42; }
    void InvalidateCode(u64, size_t) override {}
    void Writing(bool on) override {
#ifdef __APPLE__
        pthread_jit_write_protect_np(!on);
#endif
    }
};

static void Handler(int s, siginfo_t*, void*) { got = s; siglongjmp(back, 1); }

struct Regs { u64 x[31]; u64 sp; u32 nzcv, fpcr, fpsr, pad; u64 v[32][2]; };
static u64 area[2 + sizeof(Regs) / 8 + 64];
// the code: load everything, the instructions, store everything
static std::vector<u32> head, tail;
static void BuildFrame() {
    const auto c = [](std::vector<u32>& v, u32 at, u64 value) { for (u32 h = 0; h < 4; h++) v.push_back((h ? 0xF2800000 : 0xD2800000) | h << 21 | (u32)(value >> h * 16 & 0xFFFF) << 5 | at); };
    const u64 r = (u64)&area[2];
    const auto ldr = [](u32 t, u32 off) { return 0xF9400000 | off / 8 << 10 | 30 << 5 | t; };
    const auto str = [](u32 t, u32 off) { return 0xF9000000 | off / 8 << 10 | 30 << 5 | t; };
    const u32 V = offsetof(Regs, v), S = offsetof(Regs, sp), N = offsetof(Regs, nzcv);
    // save the caller's
    for (int k = 0; k < 6; k++) head.push_back(0xA9BF0000 | (20 + 2 * k) << 10 | 31 << 5 | (19 + 2 * k)); // stp x,x,[sp,-16]!
    for (int k = 0; k < 4; k++) head.push_back(0x6DBF0000 | (9 + 2 * k) << 10 | 31 << 5 | (8 + 2 * k));
    c(head, 30, r);
    head.push_back(0x910003E0); // mov x0, sp
    head.push_back(0xF81F0000 | (0x1F8 & 0x1FF) << 12 | 30 << 5 | 0); // (stur x0,[x30,#-8])
    head.back() = 0xF8000000 | (0x1F8u) << 12 | 30 << 5 | 0;
    for (u32 k = 0; k < 32; k++) head.push_back(0x3DC00000 | (V / 16 + k) << 10 | 30 << 5 | k);
    head.push_back(ldr(0, S)); head.push_back(0x9100001F);
    head.push_back(0xB9400000 | N / 4 << 10 | 30 << 5); head.push_back(0xD51B4200);
    head.push_back(0xB9400000 | (N / 4 + 1) << 10 | 30 << 5); head.push_back(0xD51B4400);
    head.push_back(0xB9400000 | (N / 4 + 2) << 10 | 30 << 5); head.push_back(0xD51B4420);
    for (u32 k = 0; k < 30; k++) { if (k == 18) continue; head.push_back(ldr(k, k * 8)); }
    head.push_back(ldr(30, 240));
    // x30 goes to TPIDR_EL0 for a moment
    tail.push_back(0xD51BD040 | 30);
    c(tail, 30, r);
    for (u32 k = 0; k < 30; k++) { if (k == 18) continue; tail.push_back(str(k, k * 8)); }
    tail.push_back(0xD53BD040); tail.push_back(str(0, 240));
    tail.push_back(0x910003E0); tail.push_back(str(0, S));
    tail.push_back(0xD53B4200); tail.push_back(0xB9000000 | N / 4 << 10 | 30 << 5);
    tail.push_back(0xD53B4420); tail.push_back(0xB9000000 | (N / 4 + 2) << 10 | 30 << 5);
    tail.push_back(0xD2800000); tail.push_back(0xD51B4400); tail.push_back(0xD51B4420);
    for (u32 k = 0; k < 32; k++) tail.push_back(0x3D800000 | (V / 16 + k) << 10 | 30 << 5 | k);
    tail.push_back(0xF8400000 | 0x1F0u << 12 | 30 << 5 | 0); tail.push_back(0xD51BD040); // the old TPIDR
    tail.push_back(0xF8400000 | 0x1F8u << 12 | 30 << 5 | 0); tail.push_back(0x9100001F);
    for (int k = 3; k >= 0; k--) tail.push_back(0x6CC10000 | (9 + 2 * k) << 10 | 31 << 5 | (8 + 2 * k));
    for (int k = 5; k >= 0; k--) tail.push_back(0xA8C10000 | (20 + 2 * k) << 10 | 31 << 5 | (19 + 2 * k));
    tail.push_back(0xD65F03C0);
}
static Regs& R() { return *reinterpret_cast<Regs*>(&area[2]); }

int main(int argc, char** argv) {
    const long rounds = argc > 1 ? atol(argv[1]) : 20000; std::mt19937_64 rng(argc > 2 ? atol(argv[2]) : 1);
    native_data = (u8*)mmap((void*)Data, DataSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_FIXED, -1, 0);
    guest_data = (u8*)mmap(nullptr, DataSize, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
#ifdef __APPLE__
    constexpr int jit_memory = MAP_JIT;
#else
    constexpr int jit_memory = 0;
#endif
    native_code = (u32*)mmap(nullptr, 65536, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS | jit_memory, -1, 0);
    u8* mem = (u8*)mmap(nullptr, 8 << 20, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANONYMOUS | jit_memory, -1, 0);
    u64* tables = (u64*)mmap(nullptr, ((u64{1} << 27) + DirectTables::Front) * 8, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0) + DirectTables::Front;
    if (native_data != (u8*)Data || mem == MAP_FAILED) { puts("no memory"); return 2; }
    for (u64 p = 0; p < 8; p++) {
        const u64 index = (Data >> 12) + p, value = (u64)guest_data - Data;
        const bool c = p == 2 || p == 5; // reads direct, writes slow
        if (p != 6) tables[index] = (value & ((u64{1} << 56) - 1)) | (c ? u64{0xB} << 60 : 0);
    }
    Callbacks cb; DirectCode code(mem, mem, 8 << 20); DirectJit jit({&cb, tables, 27, false, 0, &code});
    setvbuf(stdout, nullptr, _IOLBF, 0); BuildFrame();
    stack_t ss{}; ss.ss_sp = malloc(65536); ss.ss_size = 65536; sigaltstack(&ss, nullptr);
    struct sigaction sa{}; sa.sa_sigaction = Handler; sa.sa_flags = SA_SIGINFO | SA_ONSTACK; for (int s : {SIGILL, SIGSEGV, SIGBUS, SIGTRAP}) sigaction(s, &sa, nullptr);
    u64 tp; asm("mrs %0, tpidr_el0" : "=r"(tp)); area[0] = tp;
    long ran = 0, illegal = 0, unknown = 0, bad = 0; std::map<std::string, long> kinds;
    const u32 regs[] = {0, 1, 2, 15, 16, 17, 27, 28, 28, 27, 16, 17, 19, 26, 29, 30, 31, 31};
    const auto reg = [&] { u32 r; do r = rng() % 3 ? regs[rng() % 18] : (u32)(rng() % 32); while (r == 18); return r; };
    for (long round = 0; round < rounds; round++) {
        std::vector<u32> body; std::string kind;
        const int count = 1 + rng() % 4;
        for (int k = 0; k < count; k++) {
            u32 i = (u32)rng();
            const auto put = [&](u32 bit, u32 r) { i = (i & ~(31u << bit)) | r << bit; };
            switch (rng() % 8) {
            case 0: case 1: { // data processing (immediate)
                i = (i & ~(15u << 25)) | 8u << 25 | (i & 1 << 25);
                if ((i >> 23 & 7) < 2) continue; // ADR: another pc there
                put(0, reg()); put(5, reg()); if ((i >> 23 & 7) == 7) put(16, reg()); kind += "I"; break; }
            case 2: case 3: // data processing (register)
                i = (i & ~(7u << 25)) | 5u << 25; put(0, reg()); put(5, reg()); put(16, reg()); if (rng() % 2 || (i >> 10 & 31) == 18) put(10, reg()); kind += "R"; break;
            case 4: { // floating point and vectors, more often those with ordinary registers
                i = (i & ~(7u << 25)) | 7u << 25;
                const u32 what = rng() % 6;
                if (what == 0) i = (i & 0x80DF03FF) | 0x1E200000;
                if (what == 1) i = (i & 0x80DFFFFF) | 0x1E000000;
                if (what == 2) i = (i & 0x401F7BFF) | 0x0E000400;
                put(0, reg()); put(5, reg()); kind += "V"; break; }
            default: { // loads and stores
                u32 b; do b = reg(); while (false);
                u64 address = Data + 0x400 + rng() % (DataSize - 0x800);
                if (rng() % 3 == 0) address = Data + (1 + rng() % 7) * 0x1000 - rng() % 70;
                const u32 form = rng() % 9; u32 t = reg(), t2 = reg(); if (b == 31) address &= ~15ULL;
                if (t == b) t = (b + 1) % 16; if (t2 == b || t2 == t) t2 = (t + 1) % 16 == b ? (t + 2) % 16 : (t + 1) % 16;
                const bool vec = rng() % 3 == 0; const u32 size = rng() % 4; const u32 V = vec ? 1u << 26 : 0; u32 m = reg();
                kind += "abcdefghi"[form];
                bool offset = false;
                if (form == 0) { address -= 512; i = 0x39000000 | size << 30 | V | (u32)(rng() % 4) << 22 | (u32)(rng() % 64) << 10; }
                if (form == 1) i = 0x38000000 | size << 30 | V | (u32)(rng() % 4) << 22 | (u32)(rng() % 512) << 12 | (u32)(rng() % 2 ? 1 + 2 * (rng() % 2) : 0) << 10;
                if (form == 2) { offset = true; while (m == b || m == t || m == 31) m = rng() % 16; i = 0x38200800 | size << 30 | V | (u32)(rng() % 4) << 22 | m << 16 | (u32)(2 + 4 * (rng() % 2) + rng() % 2) << 13 | (u32)(rng() % 2) << 12; }
                if (form == 3 || form == 4) i = 0x28000000 | (u32)(rng() % 3) << 30 | V | (u32)(rng() % 4) << 23 | (u32)(rng() % 2) << 22 | (u32)(rng() % 128) << 15 | t2 << 10;
                if (form == 5) i = (0x0C000000 | ((u32)rng() & 0x40C0FC00));
                if (form == 6) i = (0x0D000000 | ((u32)rng() & 0x40E0FC00));
                if (form == 5 || form == 6) { if (i >> 23 & 1) { m = rng() % 2 ? 31 : reg(); while (m == b) m = rng() % 16; offset = m != 31; i |= m << 16; } }
                if (form == 7) { address &= ~15ULL; i = 0x08808000 | size << 30 | (u32)(rng() % 2) << 22 | 31 << 16 | 31 << 10; if (address >= Data + DataSize - 64) address -= 256; }
                if (form == 8) { // exclusive pair of instructions
                    address &= ~15ULL; const u32 p = size >= 2 && rng() % 3 == 0 ? 1u << 21 : 0; const u32 o = (u32)(rng() % 2) << 15;
                    if (b == t2) t2 = 5; u32 s = 9; while (s == b || s == t || s == t2) s++;
                    if (rng() % 4 == 0 && b != 16 && t != 16 && t2 != 16) s = 16;
                    for (int h = 0; h < 3; h++) if (b != 31) body.push_back((h ? 0xF2800000 : 0xD2800000) | h << 21 | (u32)(address >> h * 16 & 0xFFFF) << 5 | b);
                    if (b == 31) { for (int h = 0; h < 3; h++) body.push_back((h ? 0xF2800000 : 0xD2800000) | h << 21 | (u32)(address >> h * 16 & 0xFFFF) << 5 | 14); body.push_back(0x910001DF); }
                    if (rng() % 8) body.push_back(0x08400000 | size << 30 | p | 31 << 16 | o | (p ? t2 : 31) << 10 | b << 5 | t);
                    else body.push_back(0xD5033F5F);
                    if (rng() % 6 == 0) body.push_back(0xD5033F5F); // CLREX
                    body.push_back(0x08000000 | size << 30 | p | s << 16 | o | (p ? t2 : 31) << 10 | b << 5 | t);
                    continue; }
                // the base (and an offset) get their values first
                const u32 set = b == 31 ? 14 : b;
                for (int h = 0; h < 3; h++) body.push_back((h ? 0xF2800000 : 0xD2800000) | h << 21 | (u32)(address >> h * 16 & 0xFFFF) << 5 | set);
                if (b == 31) body.push_back(0x910001DF);
                if (offset) { if (m == set) continue; body.push_back((rng() % 2 ? 0x92800000 : 0xD2800000) | (u32)(rng() % 60) << 5 | m); }
                put(0, t); put(5, b);
                break; }
            }
            body.push_back(i);
        }
        if (rng() % 2) { // many accesses near a few registers
            body.clear(); kind = "N"; const int count = 2 + rng() % 14, bases = 1 + rng() % 3; u32 base[3], data[8];
            for (int k = 0; k < bases; k++) { do base[k] = reg(); while (base[k] == 14 || (k && base[k] == base[0]) || (k == 2 && base[k] == base[1])); }
            const auto is_base = [&](u32 r) { for (int k = 0; k < bases; k++) if (base[k] == r) return true; return false; };
            for (u32& d : data) do d = reg(); while (is_base(d));
            for (int k = 0; k < bases; k++) {
                u64 address = Data + 0x900 + rng() % (DataSize - 0x1200); if (rng() % 3 == 0) address = Data + (1 + rng() % 7) * 0x1000 - rng() % 200;
                if (rng() % 2) address &= ~7ULL; if (base[k] == 31) address &= ~15ULL; const u32 to = base[k] == 31 ? 14 : base[k];
                for (int h = 0; h < 3; h++) body.push_back((h ? 0xF2800000 : 0xD2800000) | h << 21 | (u32)(address >> h * 16 & 0xFFFF) << 5 | to);
                if (to == 14) body.push_back(0x910001DF);
            }
            for (int k = 0; k < count; k++) {
                const u32 b = base[rng() % bases], t = data[rng() % 8]; u32 t2 = data[rng() % 8]; if (t2 == t) t2 = t == 31 ? 31 : 31; const u32 V = rng() % 4 ? 0 : 1u << 26, size = V ? rng() % 4 : rng() % 3 ? 3 : rng() % 4;
                const u32 move = (u32)(rng() % 9) * 16; u32 i = 0;
                switch (rng() % 10) {
                case 0: case 1: case 2: i = 0x39000000 | size << 30 | V | (u32)(rng() % (V ? 2 : size == 3 ? 2 : size == 2 ? 3 : 4)) << 22 | (u32)(rng() % 30) << 10; break;
                case 3: i = 0x38000000 | size << 30 | V | (u32)(rng() % 2) << 22 | (u32)(rng() % 512) << 12; break;
                case 4: case 5: i = 0x28000000 | (V ? (u32)(rng() % 3) : 2) << 30 | V | 2u << 23 | (u32)(rng() % 2) << 22 | (u32)(rng() % 128) << 15 | t2 << 10; break;
                case 6: if (b == t || b == t2) continue; i = 0xA8000000 | (u32)(rng() % 2 ? 1 : 3) << 23 | (u32)(rng() % 2) << 22 | ((move / 8 * (rng() % 2 ? 1 : 127)) & 127) << 15 | t2 << 10; break;
                case 7: i = (rng() % 2 ? 0x91000000 : 0xD1000000) | move << 10; body.push_back(i | b << 5 | b); continue;
                case 8: i = 0x8B000000 | data[rng() % 8] << 16; body.push_back(i | t2 << 5 | t); continue;
                default: i = 0x0C000000 | (rng() % 2 ? 0x40000000u : 0) | (u32)(rng() % 2) << 22 | (rng() % 2 ? 0x7000u : 0xA000u) | (u32)(rng() % 4) << 10; if (rng() % 2) i |= 0x009F0000; break;
                }
                body.push_back(i | b << 5 | t);
            }
        }
        if (body.empty()) continue;
        Regs start{};
        for (auto& x : start.x) x = rng() % 4 == 0 ? rng() % 64 : rng() % 4 == 0 ? ~(rng() % 64) : rng();
        start.x[18] = 0; start.sp = Data + 0x4000; start.nzcv = (u32)(rng() % 16) << 28; start.fpcr = rng() % 3 ? 0 : (u32)(rng() % 8) << 22 | (u32)(rng() % 4) << 24 & 0x03000000;
        start.fpcr &= 0x07C00000; for (auto& v : start.v) { v[0] = rng(); v[1] = rng(); if (rng() % 2) { const float f = (float)(int)(rng() % 2000) / 7 - 100; memcpy(&v[0], &f, 4); } else if (rng() % 2) { const double d = (double)(int)(rng() % 2000) / 7 - 100; memcpy(&v[0], &d, 8); } }
        for (u64 k = 0; k < DataSize; k += 8) { const u64 value = rng(); memcpy(native_data + k, &value, 8); memcpy(guest_data + k, &value, 8); }
        // as it is
        cb.Writing(true);
        size_t n = 0; for (u32 w : head) native_code[n++] = w; for (u32 w : body) native_code[n++] = w; for (u32 w : tail) native_code[n++] = w;
        __builtin___clear_cache((char*)native_code, (char*)(native_code + n));
        cb.Writing(false);
        R() = start; got = 0;
        if (sigsetjmp(back, 1) == 0) reinterpret_cast<void (*)()>(native_code)();
        else { asm("msr fpcr, xzr"); illegal++; continue; }
        const Regs want = R();
        // through the engine
        guest_words = 0; for (u32 w : body) guest_code[guest_words++] = w; guest_code[guest_words++] = 0xD4000001 | 0x1234 << 5;
        jit.Clear(); auto& s = jit.state;
        memcpy(s.x, start.x, sizeof(s.x)); s.sp = start.sp; memcpy(s.v, start.v, sizeof(s.v)); s.nzcv = start.nzcv; s.fpcr = start.fpcr; s.fpsr = 0; s.pc = Code; s.exclusive_address = ~0ULL;
        DirectStop why;
        if (sigsetjmp(back, 1) == 0) why = jit.Run();
        else { printf("round %ld %s: the engine crashed (%d)\n", round, kind.c_str(), got); for (u32 w : body) printf(" %08x", w); puts(""); if (++bad > 12) return 1; continue; }
        if (why == DirectStop::Unknown) { unknown++; continue; }
        ran++; for (char ch : kind) kinds[std::string(1, ch)]++;
        std::string diff; char text[160];
        if (why != DirectStop::Svc || jit.svc() != 0x1234 || s.pc != Code + guest_words * 4) diff += " stop";
        for (int k = 0; k < 31; k++) if (k != 18 && s.x[k] != want.x[k]) { snprintf(text, 160, " x%d %llx/%llx", k, (long long)s.x[k], (long long)want.x[k]); diff += text; }
        if (s.sp != want.sp) diff += " sp"; if (s.nzcv != want.nzcv) diff += " nzcv"; if (s.fpsr != want.fpsr) diff += " fpsr";
        for (int k = 0; k < 32; k++) if (memcmp(s.v[k], want.v[k], 16)) { snprintf(text, 160, " v%d", k); diff += text; }
        if (memcmp(native_data, guest_data, DataSize)) diff += " memory";
#ifdef __APPLE__ // (where the original's x30 waits for a moment, macOS puts the number of the core when it changes threads)
        if (want.x[30] < 64 && diff.starts_with(" x30 ") && diff.find(' ', 5) == std::string::npos) diff.clear();
#endif
        if (!diff.empty()) { printf("round %ld %s:%s\n", round, kind.c_str(), diff.c_str()); for (u32 w : body) printf(" %08x", w); puts(""); if (++bad > 12) return 1; }
    }
    printf("%s: %ld programs the same, %ld wrong; %ld not valid, %ld for somebody else; slow paths %llu;", bad ? "BAD" : "ok", ran - bad, bad, illegal, unknown, (long long)jit.statistics.slow);
    for (auto& [k, v] : kinds) printf(" %s%ld", k.c_str(), v); puts("");
    return bad != 0;
}
