// Runs ordinary compiled code through DirectJit: the results have to be those of the code itself. Also takes the time.
#include "../eden/direct_jit.h"
#include <algorithm>
#include <chrono>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <map>
#include <mutex>
#include <string>
#include <thread>
#include <vector>
#include <sys/mman.h>
#include <cerrno>
#include <unistd.h>
#ifdef __linux__
#include <sys/syscall.h>
#endif
#ifdef __APPLE__
#include <pthread.h>
#include <libkern/OSCacheControl.h>
#endif
using namespace Hinoki;
using u8 = std::uint8_t; using u32 = std::uint32_t; using u64 = std::uint64_t;
// The engine asks for memory in the middle of the programs, also when those are inside the allocator: one that does not mind
static std::atomic<std::size_t> pool_used{0};
static std::uint8_t* const pool = static_cast<std::uint8_t*>(mmap(nullptr, std::size_t{4} << 30, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0));
constexpr std::uint64_t Low = 0x2100000000; constexpr std::size_t Size = 64 << 20; // the memory of the programs, seen by the engine at Low
static bool InProgram() { std::uint64_t sp; asm("mov %0, sp" : "=r"(sp)); return sp - Low < Size; } // (what it gives back is simply left)
static thread_local void* unused[40];
void* operator new(std::size_t n) {
    const int kind = 64 - __builtin_clzll(n + 31);
    if (!InProgram() && unused[kind]) { void* const p = unused[kind]; memcpy(&unused[kind], p, 8); return p; }
    std::uint8_t* const p = pool + pool_used.fetch_add(std::size_t{16} + (std::size_t{1} << kind)); if (p > pool + (std::size_t{4} << 30) - (1 << 20)) { (void)!write(2, "pool full\n", 10); _exit(3); }
    memcpy(p, &kind, 4); return p + 16;
}
void* operator new(std::size_t n, const std::nothrow_t&) noexcept { return operator new(n); }
void operator delete(void*, const std::nothrow_t&) noexcept {}
void operator delete(void* p) noexcept { if (!p || InProgram()) return; int kind; memcpy(&kind, static_cast<std::uint8_t*>(p) - 16, 4); memcpy(p, &unused[kind], 8); unused[kind] = p; }
void operator delete(void* p, std::size_t) noexcept { operator delete(p); }
#ifdef __APPLE__ // (the ones in Apple's library use instructions the Switch does not have)
extern "C" __attribute__((no_builtin)) void* memmove(void* to, const void* from, std::size_t n) {
    auto* d = static_cast<std::uint8_t*>(to); auto* s = static_cast<const std::uint8_t*>(from);
    if (d <= s) for (std::size_t k = 0; k < n; k++) d[k] = s[k]; else while (n--) d[n] = s[n];
    return to;
}
extern "C" void* memcpy(void* to, const void* from, std::size_t n) { return memmove(to, from, n); }
#endif
#define GUEST __attribute__((noinline)) static

static u8* memory;

GUEST u64 Integers(u8* m, u64 n) { u64 a = n, b = 7; for (u64 k = 0; k < n * 1000; k++) { a = a * 6364136223846793005ULL + b; b ^= a >> 13; if (a & 64) b += k; } return a ^ b; }
GUEST u64 Memory(u8* m, u64 n) { u32* v = (u32*)m; for (u32 k = 0; k < 65536; k++) v[k] = k * 2654435761u; u64 s = 0; for (u64 r = 0; r < n; r++) for (u32 k = 1; k < 65536; k++) { v[k] += v[k - 1] >> 3; s += v[(v[k] >> 7) & 65535]; } return s; }
struct Node { Node* next; Node* other; float x, y, z; u32 id; };
GUEST u64 Pointers(u8* m, u64 n) { Node* v = (Node*)m; const u32 c = 4096; for (u32 k = 0; k < c; k++) v[k] = {&v[(k * 1103u + 7) % c], &v[(k * 31u) % c], (float)k, 1, 2, k}; Node* p = v; u64 s = 0; for (u64 k = 0; k < n * 1000; k++) { p->x += p->y * 0.5f; s += p->id; p = (p->id & 1) ? p->next : p->other; if (p->x > 1e6f) p->x = 0; if (p == p->next) p = &v[k % c]; } return s; }
GUEST u64 Floats(u8* m, u64 n) { float* v = (float*)m; for (u32 k = 0; k < 4096; k++) v[k] = (float)k * 0.25f; for (u64 r = 0; r < n; r++) for (u32 k = 0; k < 4096 - 16; k += 4) for (u32 j = 0; j < 4; j++) v[k + j] = v[k + j] * 0.99f + v[k + 4 + j] * v[k + 8 + j] * 1e-4f; double s = 0; for (u32 k = 0; k < 4096; k++) s += std::sqrt(std::fabs((double)v[k])); u64 out; memcpy(&out, &s, 8); return out; }
struct Shape { virtual u32 Area(u32) const = 0; u32 w; Shape(u32 q) : w(q) {} };
struct Square : Shape { using Shape::Shape; __attribute__((noinline)) u32 Area(u32 k) const override { return w * w + k; } };
struct Line : Shape { using Shape::Shape; __attribute__((noinline)) u32 Area(u32 k) const override { return w ^ k; } };
struct Other : Shape { using Shape::Shape; __attribute__((noinline)) u32 Area(u32 k) const override { return w - (k >> 3); } };
GUEST u64 Calls(u8* m, u64 n) { Shape** v = (Shape**)m; u8* p = m + 65536; for (u32 k = 0; k < 256; k++, p += 32) v[k] = k * 7 % 3 == 0 ? (Shape*)new (p) Square(k) : k % 3 == 1 ? (Shape*)new (p) Line(k) : (Shape*)new (p) Other(k); u64 s = 0; for (u64 r = 0; r < n * 4; r++) for (u32 k = 0; k < 256; k++) s += v[k]->Area((u32)s); return s; }
GUEST u64 Fib(u64 n) { return n < 2 ? n : Fib(n - 1) + Fib(n - 2); }
GUEST u64 Recursion(u8*, u64 n) { return Fib(n); }
GUEST u64 Locks(u8* m, u64 n) { auto* v = (std::atomic<u32>*)m; *v = 0; for (u64 k = 0; k < n * 100; k++) { u32 a, b; asm volatile("1: ldaxr %w0, %2\n add %w0, %w0, #3\n stlxr %w1, %w0, %2\n cbnz %w1, 1b" : "=&r"(a), "=&r"(b), "+Q"(*(u32*)v)); } return *v; }
GUEST u64 Sorting(u8* m, u64 n) { u64* v = (u64*)m; u64 x = 88172645463325252ULL; for (u64 k = 0; k < n * 100; k++) { x ^= x << 13; x ^= x >> 7; x ^= x << 17; v[k] = x; } std::sort(v, v + n * 100, [](u64 a, u64 b) { return a < b; }); std::stable_sort(v, v + n * 100, [](u64 a, u64 b) { return (u32)a < (u32)b; }); u64 s = 0; for (u64 k = 0; k < n * 100; k++) s = s * 31 + v[k]; return s; }
GUEST u64 Library(u8* m, u64 n) { // the C++ library: tables, allocations, text, numbers
    std::map<std::string, double> all; char text[256];
    for (u64 k = 0; k < n; k++) { snprintf(text, sizeof(text), "%08llx-%s-%.3f", (unsigned long long)(k * 2654435761u), k % 3 ? "abc" : "defghi", std::sin((double)k) * 1000); all[text] += std::pow(1.01, (double)(k % 100)) + strtod(text + 9 + 4, nullptr); if (k % 5 == 0) all.erase(all.begin()); }
    u64 s = 0; for (auto& [k, v] : all) { snprintf(text, sizeof(text), "%s=%.17g", k.c_str(), v); for (const char* c = text; *c; c++) s = s * 131 + (u8)*c; } return s; }

struct Callbacks : DirectCallbacks {
    u8* At(u64 a) { return a - Low < Size ? memory + (a - Low) : reinterpret_cast<u8*>(a); }
    std::optional<u32> ReadCode(u64 a) override { u32 v; memcpy(&v, At(a), 4); return v; }
    void Read(u64 a, void* d, size_t n) override { memcpy(d, At(a), n); }
    void Write(u64 a, const void* d, size_t n) override { memcpy(At(a), d, n); }
    bool Swap(u64 a, const void* e, const void* d, size_t n) override {
        if (n == 1) { u8 x = *(const u8*)e; return __atomic_compare_exchange_n(At(a), &x, *(const u8*)d, false, 5, 5); }
        if (n == 4) { u32 x = *(const u32*)e; return __atomic_compare_exchange_n((u32*)At(a), &x, *(const u32*)d, false, 5, 5); }
        if (n == 8) { u64 x = *(const u64*)e; return __atomic_compare_exchange_n((u64*)At(a), &x, *(const u64*)d, false, 5, 5); }
        printf("swap %zu\n", n); abort(); }
    u64 Ticks() override { return 0; }
    void InvalidateCode(u64, size_t) override {}
    void Writing(bool on) override {
#ifdef __APPLE__
        pthread_jit_write_protect_np(!on);
#endif
    }
};
static u64* tables;
#ifdef HK_DYNARMIC // the same through Dynarmic, set up as the Switch core does it
#include <dynarmic/interface/A64/a64.h>
#include <dynarmic/interface/A64/config.h>
#include <dynarmic/interface/exclusive_monitor.h>
extern "C" bool HKPoolMode() { return false; }
void AssertFailSoftImpl() { puts("assert"); }
void AssertFatalImpl() { abort(); }
extern "C" bool HKTake(std::size_t, void**, void**) { return false; }
extern "C" void HKReturn(void*, void*, std::size_t) {}
struct Before final : Dynarmic::A64::UserCallbacks {
    Callbacks cb; Dynarmic::ExclusiveMonitor monitor{1}; std::optional<Dynarmic::A64::Jit> jit; u64 tpidr{}, tpidrro{}; std::uint32_t svc{};
    template <class T> T R(u64 a) { T v; cb.Read(a, &v, sizeof(v)); return v; }
    std::optional<std::uint32_t> MemoryReadCode(u64 a) override { return cb.ReadCode(a); }
    std::uint8_t MemoryRead8(u64 a) override { return R<u8>(a); } std::uint16_t MemoryRead16(u64 a) override { return R<std::uint16_t>(a); }
    std::uint32_t MemoryRead32(u64 a) override { return R<u32>(a); } std::uint64_t MemoryRead64(u64 a) override { return R<u64>(a); }
    Dynarmic::A64::Vector MemoryRead128(u64 a) override { return R<Dynarmic::A64::Vector>(a); }
    void MemoryWrite8(u64 a, std::uint8_t v) override { cb.Write(a, &v, 1); } void MemoryWrite16(u64 a, std::uint16_t v) override { cb.Write(a, &v, 2); }
    void MemoryWrite32(u64 a, std::uint32_t v) override { cb.Write(a, &v, 4); } void MemoryWrite64(u64 a, std::uint64_t v) override { cb.Write(a, &v, 8); }
    void MemoryWrite128(u64 a, Dynarmic::A64::Vector v) override { cb.Write(a, &v, 16); }
    bool MemoryWriteExclusive32(u64 a, std::uint32_t v, std::uint32_t e) override { return cb.Swap(a, &e, &v, 4); }
    bool MemoryWriteExclusive64(u64 a, std::uint64_t v, std::uint64_t e) override { return cb.Swap(a, &e, &v, 8); }
    void ExceptionRaised(u64 pc, Dynarmic::A64::Exception) override { printf("exception at %llx\n", (unsigned long long)pc); exit(1); }
    void CallSVC(std::uint32_t n) override { svc = n; jit->HaltExecution(Dynarmic::HaltReason::UserDefined1); }
    void AddTicks(u64) override {} u64 GetTicksRemaining() override { return 1 << 20; } u64 GetCNTPCT() override { return 0; }
    Before() {
        Dynarmic::A64::UserConfig c; c.callbacks = this; c.global_monitor = &monitor; c.page_table = (void**)tables; c.page_table_address_space_bits = 39;
        c.page_table_marked_bit = 63; c.page_table_marked_reads_direct = true; c.silently_mirror_page_table = true; c.absolute_offset_page_table = true;
        c.detect_misaligned_access_via_page_table = 16 | 32 | 64 | 128; c.only_detect_misalignment_via_page_table_on_page_boundary = true;
        c.tpidr_el0 = &tpidr; c.tpidrro_el0 = &tpidrro; c.define_unpredictable_behaviour = true; c.wall_clock_cntpct = true; c.enable_cycle_counting = false;
        c.code_cache_size = 32 << 20; c.unsafe_optimizations = true; c.optimizations |= Dynarmic::OptimizationFlag::Unsafe_UnfuseFMA | Dynarmic::OptimizationFlag::Unsafe_IgnoreGlobalMonitor;
        jit.emplace(c);
    }
    u64 Call(u64 (*f)(u8*, u64), u64 n) {
        std::array<u64, 31> x{}; x[0] = Low; x[1] = n; x[30] = Low + Size - 4096; jit->SetRegisters(x); jit->SetSP(Low + Size - 8192); jit->SetPC((u64)f); jit->SetFpcr(0);
        asm("mrs %0, tpidrro_el0" : "=r"(tpidrro)); asm("mrs %0, tpidr_el0" : "=r"(tpidr));
        do jit->Run(); while (svc != 7); svc = 0; return jit->GetRegister(0);
    }
};
#endif
struct Machine {
    Callbacks cb; DirectCode* code; DirectJit* jit; u8* mem;
    explicit Machine(unsigned core, size_t size = 32 << 20, DirectCode* shared = nullptr) {
#ifdef __APPLE__
        constexpr int more = MAP_JIT;
#else
        constexpr int more = 0;
#endif
        mem = (u8*)mmap(nullptr, 32 << 20, PROT_READ | PROT_WRITE | PROT_EXEC, MAP_PRIVATE | MAP_ANON | more, -1, 0);
        if (mem == MAP_FAILED) { puts("no memory for code"); exit(2); }
        code = shared ? shared : new DirectCode(mem, mem, size);
        jit = new DirectJit({&cb, tables, 27, false, core, code});
    }
    u64 Call(u64 (*f)(u8*, u64), u64 at, u64 n) {
        auto& s = jit->state; for (auto& x : s.x) x = 0x1111111111111111;
        s.x[0] = Low + at; s.x[1] = n; s.x[30] = Low + Size - 4096; s.sp = Low + Size - 8192 - at / 2; s.pc = (u64)f; s.fpcr = 0;
#ifdef __APPLE__
        asm("mrs %0, tpidrro_el0" : "=r"(s.tpidrro)); 
#else
        asm("mrs %0, tpidr_el0" : "=r"(s.tpidr));
#endif
        for (;;) { const DirectStop why = jit->Run(); if (why == DirectStop::Halted) { halts++; continue; } if (why == DirectStop::Svc && jit->svc() == 7) return s.x[0]; if (why == DirectStop::Svc && System(s)) continue; printf("stop %d at %llx\n", (int)why, (unsigned long long)s.pc); if (why == DirectStop::Unknown) printf("  %08x\n", *(u32*)cb.At(s.pc)); exit(1); }
    }
    u64 halts = 0;
    bool System(DirectState& s) { // (the library asks for memory)
#ifdef __linux__
        if (jit->svc() == 0) { const long r = syscall(s.x[8], s.x[0], s.x[1], s.x[2], s.x[3], s.x[4], s.x[5]); s.x[0] = r == -1 ? -errno : r; return true; }
#endif
        return false;
    }
};

#ifdef __linux__
extern "C" bool __aarch64_have_lse_atomics __attribute__((visibility("hidden")));
#endif
int main(int argc, char** argv) {
#ifdef __linux__
    __aarch64_have_lse_atomics = false; // (the Switch has none)
#endif
    setvbuf(stdout, nullptr, _IONBF, 0);
    const u64 f = argc > 1 ? atoi(argv[1]) : 1;
    memory = (u8*)mmap(nullptr, Size, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    tables = (u64*)mmap(nullptr, ((u64{1} << 27) + DirectTables::Front) * 8, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON | MAP_NORESERVE, -1, 0) + DirectTables::Front;
    for (u64 p = 0; p < Size >> 12; p++) tables[(Low >> 12) + p] = ((u64)memory - Low) & ((u64{1} << 56) - 1);
    *(u32*)(memory + Size - 4096) = 0xD4000001 | 7 << 5;
    Machine a{0};
    struct { const char* name; u64 (*f)(u8*, u64); u64 n; } all[] = {{"integers", Integers, 300 * f}, {"memory", Memory, 4 * f}, {"pointers", Pointers, 300 * f}, {"floats", Floats, 100 * f}, {"virtual calls", Calls, 200 * f}, {"recursion", Recursion, f > 20 ? 34u : 22u}, {"locks", Locks, 500 * f}, {"sorting", Sorting, 200 + 20 * f}, 
#ifdef __linux__ // (Apple's library uses newer instructions than the Switch has)
        {"library", Library, 200 * f},
#endif
    };
    int bad = 0;
    for (auto& t : all) {
        const auto now = [] { return std::chrono::steady_clock::now(); }; const auto ms = [](auto d) { return std::chrono::duration<double, std::milli>(d).count(); };
        // (as it is: the same memory at another address, so pointers are not part of any result)
        const u64 slow = a.jit->statistics.slow; double itself = 1e9, engine = 1e9; u64 want = 0, got = 0;
        for (int k = 0; k < 5; k++) { // (the shortest of five: these machines have other work too)
            const auto t0 = now(); want = t.f(memory, t.n); const auto t1 = now(); got = a.Call(t.f, 0, t.n); const auto t2 = now();
            itself = std::min(itself, ms(t1 - t0)); engine = std::min(engine, ms(t2 - t1)); if (want != got) break;
        }
        printf("%-14s %s  itself %8.2f ms, engine %8.2f ms (%.2fx), slow paths %llu\n", t.name, want == got ? "ok " : "BAD", itself, engine, engine / itself, (unsigned long long)(a.jit->statistics.slow - slow));
#ifdef HK_DYNARMIC
        static Before before; double old = 1e9; u64 also = 0;
        for (int k = 0; k < 5; k++) { const auto t3 = now(); also = before.Call(t.f, t.n); old = std::min(old, ms(now() - t3)); }
        printf("               %s  Dynarmic %8.2f ms: the engine is %.2f times as fast\n", also == want ? "ok " : "BAD", old, old / engine);
#endif
        bad += want != got;
    }
    { // hardly any room for code, so that all of it is dropped again and again
        Machine small{3, 300 << 10}; int wrong = 0; for (int k = 0; k < 3; k++) for (auto& t : all) wrong += small.Call(t.f, 0, std::min<u64>(t.n, 200)) != t.f(memory, std::min<u64>(t.n, t.f == Recursion ? 22 : 200)) && t.f != Recursion;
        printf("little room    %s  dropped %llu times, %llu pieces made again\n", wrong ? "BAD" : "ok ", (unsigned long long)small.jit->statistics.clears, (unsigned long long)small.jit->statistics.again); bad += wrong; }
    // two cores on one lock, with somebody who keeps stopping them
    { std::atomic<bool> done{false}; *(std::atomic<u32>*)memory = 0; std::vector<std::thread> t; Machine* m[2]{nullptr, nullptr}; std::atomic<int> ready{0};
      auto body = +[](u8* p, u64 n) __attribute__((noinline)) -> u64 { for (u64 k = 0; k < n; k++) { u32 a, b; asm volatile("1: ldaxr %w0, %2\n add %w0, %w0, #1\n stlxr %w1, %w0, %2\n cbnz %w1, 1b" : "=&r"(a), "=&r"(b), "+Q"(*(u32*)p)); } return 0; };
      for (unsigned c = 0; c < 2; c++) t.emplace_back([&, c] { auto* x = new Machine(1 + c); m[c] = x; ready++; auto& s = x->jit->state;
          for (auto& r : s.x) r = 0; s.x[0] = Low; s.x[1] = 100000 * f; s.x[30] = Low + Size - 4096; s.sp = Low + Size - 65536 * (c + 1); s.pc = (u64)body;
          for (;;) { const auto why = x->jit->Run(); if (why == DirectStop::Halted) { x->halts++; continue; } if (why == DirectStop::Svc) break; puts("stop"); exit(1); } });
      while (ready < 2) std::this_thread::yield(); std::thread stopper([&] { while (!done) { for (auto* x : m) { x->jit->state.halt.fetch_or(1); x->jit->Invalidate((u64)body, 64); } std::this_thread::sleep_for(std::chrono::microseconds(200)); } });
      for (auto& x : t) x.join(); done = true; stopper.join(); const u32 sum = *(u32*)memory; const bool ok = sum == 200000 * f && m[0]->halts; printf("two cores      %s  %u of %llu, stopped %llu and %llu times\n", ok ? "ok " : "BAD", sum, (unsigned long long)(200000 * f), (unsigned long long)m[0]->halts, (unsigned long long)m[1]->halts); printf("               code changed %llu times\n", (unsigned long long)m[0]->jit->statistics.changes); bad += !ok; }
    // four cores that share their code, while somebody stops them and says that code has changed; then with hardly any room
    for (const size_t room : {size_t{32} << 20, size_t{400} << 10}) {
        std::atomic<int> wrong{0}, running{4}; Machine first{0, room}; Machine* m[4]{&first}; for (unsigned c = 1; c < 4; c++) m[c] = new Machine(c, 0, first.code);
        std::vector<std::thread> t; for (unsigned c = 0; c < 4; c++) t.emplace_back([&, c] {
            for (int k = 0; k < 6; k++) for (auto& p : all) { if (p.f == Recursion || !strcmp(p.name, "library")) continue; const u64 n = std::min<u64>(p.n, 40 + k); static std::mutex one; u64 want; { const std::lock_guard l{one}; want = p.f(memory + (13 << 20) * 4, n); } wrong += m[c]->Call(p.f, c * (12 << 20), n) != want; }
            running--; });
        while (running) { first.jit->Invalidate((u64)Integers, 64); for (auto* x : m) x->jit->state.halt.fetch_or(1); std::this_thread::sleep_for(std::chrono::microseconds(300)); }
        for (auto& x : t) x.join(); u64 full = 0, changes = 0, made = 0; for (auto* x : m) { full += x->jit->statistics.clears; changes += x->jit->statistics.changes; made += x->jit->statistics.compiled; }
        printf("four cores     %s  room %zu KiB: %llu pieces, full %llu times, changed %llu times\n", wrong ? "BAD" : "ok ", room >> 10, (unsigned long long)made, (unsigned long long)full, (unsigned long long)changes); bad += wrong; }
    const auto& s = a.jit->statistics; printf("%llu instructions became %.1f bytes each\n", (unsigned long long)s.instructions, (double)s.bytes / (double)s.instructions);
    printf("%s: %llu pieces of code, %llu table misses, %llu unknown\n", bad ? "BAD" : "all ok", (unsigned long long)s.compiled, (unsigned long long)s.misses, (unsigned long long)s.unknown);
    return bad;
}
