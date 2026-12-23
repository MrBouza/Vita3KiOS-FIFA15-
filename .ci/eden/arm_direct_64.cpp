// SPDX-License-Identifier: GPL-3.0-or-later
#include "core/arm/direct/arm_direct_64.h"

#if defined(__aarch64__)

#include <algorithm>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <mutex>

#include <sys/mman.h>
#ifdef __APPLE__
#include <TargetConditionals.h>
#include <pthread.h>
#endif

#include "common/hinoki_stats.h"
#include "common/logging.h"
#include "common/page_table.h"
#include "common/settings.h"
#include "core/arm/direct/direct_jit.h"
#include "core/core.h"
#include "core/core_timing.h"
#include "core/hle/kernel/k_process.h"
#include "core/memory.h"

extern "C" std::size_t HKCacheSize();
extern "C" bool HKPoolMode();
extern "C" bool HKTake(std::size_t, void**, void**);
extern "C" void HKReturn(void*, void*, std::size_t);

namespace Core {
namespace {

struct CodeMemory {
    explicit CodeMemory(std::size_t size_) : size{size_} {
        if (HKPoolMode()) {
            pool = HKTake(size, &execute, &write);
            if (!pool) execute = write = nullptr;
            return;
        }
        int flags = MAP_ANON | MAP_PRIVATE;
#if defined(__APPLE__) && !TARGET_OS_IPHONE
        flags |= MAP_JIT;
#endif
        void* const memory = mmap(nullptr, size, PROT_READ | PROT_WRITE | PROT_EXEC, flags, -1, 0);
        if (memory != MAP_FAILED) execute = write = memory;
    }
    ~CodeMemory() {
        if (pool) HKReturn(execute, write, size);
        else if (execute) munmap(execute, size);
    }
    CodeMemory(const CodeMemory&) = delete;
    CodeMemory& operator=(const CodeMemory&) = delete;

    std::size_t size;
    void* execute{};
    void* write{};
    bool pool = false;
};

/// What the cores of one game share
struct GameCode {
    explicit GameCode(std::unique_ptr<CodeMemory> memory_)
        : memory{std::move(memory_)},
          code{static_cast<u8*>(memory->write), static_cast<const u8*>(memory->execute), memory->size} {}
    std::unique_ptr<CodeMemory> memory;
    Hinoki::DirectCode code;
};

/// Games get the largest piece there is, system software a small one: the HOME Menu used to take the large ones
/// and left the game that was started from it with the small ones
std::unique_ptr<CodeMemory> MemoryFor(u64 program) {
    constexpr std::size_t MiB = 1 << 20;
    const bool system_software = program < 0x0100000000010000ULL;
    // (a jump reaches 128 MiB)
    for (const std::size_t size : {system_software ? 16 * MiB : 128 * MiB, std::min(HKCacheSize(), 128 * MiB)}) {
        if (auto memory = std::make_unique<CodeMemory>(size); memory->execute) return memory;
    }
    return nullptr;
}

std::shared_ptr<GameCode> CodeFor(Kernel::KProcess* process) {
    static std::mutex lock;
    static std::weak_ptr<GameCode> last;
    static Kernel::KProcess* owner = nullptr;
    const std::lock_guard guard{lock};
    if (owner == process) {
        if (auto known = last.lock()) return known;
    }
    auto memory = MemoryFor(process->GetProgramId());
    if (!memory) return nullptr;
    auto made = std::make_shared<GameCode>(std::move(memory));
    owner = process;
    last = made;
    LOG_WARNING(Core_ARM, "Hinoki cpu: the cores run the game's own code from {} MiB for all of them, program {:016X}",
                made->memory->size >> 20, process->GetProgramId());
    return made;
}

class ArmDirect64 final : public ArmInterface, private Hinoki::DirectCallbacks {
public:
    ArmDirect64(System& system_, Kernel::KProcess* process_, std::size_t core, std::shared_ptr<GameCode> code_,
                Common::PageTable& table)
        : ArmInterface{true}, system{system_}, process{process_}, memory{process_->GetMemory()}, code{std::move(code_)},
          jit{{
              .callbacks = this,
              .pages = reinterpret_cast<u64*>(const_cast<Common::PageTable::PageEntryData*>(table.entries.data())),
              .page_bits = static_cast<unsigned>(table.GetAddressSpaceBits() - Core::Memory::YUZU_PAGEBITS),
              .slow_loads = Settings::values.use_reactive_flushing.GetValue(),
              .core = static_cast<unsigned>(core),
              .code = &code->code,
          }} {}

    HaltReason RunThread(Kernel::KThread*) override {
        jit.state.exclusive_address = ~0ULL;
        for (;;) {
            const Hinoki::DirectStop why = jit.Run();
            Count();
            switch (why) {
            case Hinoki::DirectStop::Svc:
                return HaltReason::SupervisorCall;
            case Hinoki::DirectStop::Halted:
                return HaltReason::BreakLoop;
            case Hinoki::DirectStop::Unknown:
                // (what games use to stop on an error; they go on after it, as before)
                if (unknown++ < 20) {
                    LOG_CRITICAL(Core_ARM, "Not an instruction of the Switch: {:08X} at {:#x}", memory.Read32(jit.state.pc),
                                 jit.state.pc);
                    LogBacktrace(process);
                }
                jit.state.pc += 4;
                continue;
            case Hinoki::DirectStop::NoCode:
            default:
                LOG_CRITICAL(Core_ARM, "Cannot execute instruction at unmapped address {:#016x}", jit.state.pc);
                return HaltReason::PrefetchAbort;
            }
        }
    }
    HaltReason StepThread(Kernel::KThread* thread) override { return RunThread(thread); } // (only with a debugger)

    // (the game's process asks each core; the first time is enough, they share the code)
    void ClearInstructionCache() override { jit.Clear(); }
    void InvalidateCacheRange(u64 address, std::size_t size) override { jit.Invalidate(address, size); }
    Architecture GetArchitecture() const override { return Architecture::AArch64; }

    void GetContext(Kernel::Svc::ThreadContext& ctx) const override {
        const auto& s = jit.state;
        for (std::size_t i = 0; i < 29; i++) ctx.r[i] = s.x[i];
        ctx.fp = s.x[29];
        ctx.lr = s.x[30];
        ctx.sp = s.sp;
        ctx.pc = s.pc;
        ctx.pstate = s.nzcv & 0xF0000000;
        static_assert(sizeof(ctx.v) == sizeof(s.v));
        std::memcpy(&ctx.v, s.v, sizeof(s.v));
        ctx.fpcr = s.fpcr;
        ctx.fpsr = s.fpsr;
        ctx.tpidr = s.tpidr;
    }
    void SetContext(const Kernel::Svc::ThreadContext& ctx) override {
        auto& s = jit.state;
        for (std::size_t i = 0; i < 29; i++) s.x[i] = ctx.r[i];
        s.x[29] = ctx.fp;
        s.x[30] = ctx.lr;
        s.sp = ctx.sp;
        s.pc = ctx.pc;
        s.nzcv = ctx.pstate & 0xF0000000;
        std::memcpy(s.v, &ctx.v, sizeof(s.v));
        s.fpcr = ctx.fpcr & 0x07C80000; // (never the bits that turn a division by zero into a crash)
        s.fpsr = ctx.fpsr;
        s.tpidr = ctx.tpidr;
    }
    void SetTpidrroEl0(u64 value) override { jit.state.tpidrro = value; }

    void GetSvcArguments(std::span<uint64_t, 8> args) const override {
        for (std::size_t i = 0; i < 8; i++) args[i] = jit.state.x[i];
    }
    void SetSvcArguments(std::span<const uint64_t, 8> args) override {
        for (std::size_t i = 0; i < 8; i++) jit.state.x[i] = args[i];
    }
    u32 GetSvcNumber() const override { return jit.svc(); }

    void SignalInterrupt(Kernel::KThread*) override { jit.state.halt.fetch_or(1); }

    const Kernel::DebugWatchpoint* HaltedWatchpoint() const override { return nullptr; }
    void RewindBreakpointInstruction() override {}

private:
    std::optional<u32> ReadCode(u64 address) override {
        if (!memory.IsValidVirtualAddressRange(address, sizeof(u32))) return std::nullopt;
        return memory.Read32(address);
    }
    void Read(u64 address, void* data, std::size_t size) override {
        const auto read = [&]<class T>(T value) { std::memcpy(data, &value, sizeof(T)); };
        switch (size) {
        case 1: return read(memory.Read8(address));
        case 2: return read(memory.Read16(address));
        case 4: return read(memory.Read32(address));
        case 8: return read(memory.Read64(address));
        default: {
            // (pairs, vectors, and what is left at the end of a page)
            u8* const bytes = static_cast<u8*>(data);
            std::size_t done = 0;
            for (; done + 8 <= size; done += 8) {
                const u64 value = memory.Read64(address + done);
                std::memcpy(bytes + done, &value, 8);
            }
            for (; done < size; done++) bytes[done] = memory.Read8(address + done);
        }
        }
    }
    void Write(u64 address, const void* data, std::size_t size) override {
        const auto as = [&]<class T>(T value) {
            std::memcpy(&value, data, sizeof(T));
            return value;
        };
        switch (size) {
        case 1: return memory.Write8(address, as(u8{}));
        case 2: return memory.Write16(address, as(u16{}));
        case 4: return memory.Write32(address, as(u32{}));
        case 8: return memory.Write64(address, as(u64{}));
        default: {
            const u8* const bytes = static_cast<const u8*>(data);
            std::size_t done = 0;
            for (; done + 8 <= size; done += 8) {
                u64 value;
                std::memcpy(&value, bytes + done, 8);
                memory.Write64(address + done, value);
            }
            for (; done < size; done++) memory.Write8(address + done, bytes[done]);
        }
        }
    }
    bool Swap(u64 address, const void* expected, const void* data, std::size_t size) override {
        const auto as = []<class T>(const void* from, T value) {
            std::memcpy(&value, from, sizeof(T));
            return value;
        };
        switch (size) {
        case 1: return memory.WriteExclusive8(address, as(data, u8{}), as(expected, u8{}));
        case 2: return memory.WriteExclusive16(address, as(data, u16{}), as(expected, u16{}));
        case 4: return memory.WriteExclusive32(address, as(data, u32{}), as(expected, u32{}));
        case 8: return memory.WriteExclusive64(address, as(data, u64{}), as(expected, u64{}));
        default: return memory.WriteExclusive128(address, as(data, u128{}), as(expected, u128{}));
        }
    }
    u64 Ticks() override { return system.CoreTiming().GetClockTicks(); }
    void InvalidateCode(u64 address, std::size_t size) override { jit.Invalidate(address, size); }
    void Writing([[maybe_unused]] bool on) override {
#if defined(__APPLE__) && !TARGET_OS_IPHONE
        pthread_jit_write_protect_np(!on);
#endif
    }

    // For the log, now and then
    void Count() {
        const auto& now = jit.statistics;
        if (now.slow - counted.slow < 4096 && now.compiled - counted.compiled < 64 && now.clears == counted.clears &&
            now.changes == counted.changes) return;
        Common::hk_cpu_compiled += now.compiled - counted.compiled;
        Common::hk_cpu_us += now.ns / 1000 - counted.ns / 1000;
        Common::hk_cpu_clears += now.clears - counted.clears;
        Common::hk_cpu_changes += now.changes - counted.changes;
        Common::hk_code_used = code->code.Used();
        Common::hk_cpu_slow += now.slow - counted.slow;
        Common::hk_cpu_gpu_pages += now.marked - counted.marked;
        Common::hk_cpu_clock += now.clock - counted.clock;
        counted = now;
    }

    System& system;
    Kernel::KProcess* process;
    Core::Memory::Memory& memory;
    std::shared_ptr<GameCode> code;
    Hinoki::DirectJit jit;
    Hinoki::DirectJit::Statistics counted;
    unsigned unknown = 0;
};

} // namespace

std::unique_ptr<ArmInterface> MakeArmDirect64(System& system, Kernel::KProcess* process, std::size_t core_index) {
    if (!Common::hk_direct_cpu || system.DebuggerEnabled() || !system.IsMulticore() ||
        core_index >= Hinoki::DirectTables::Cores) {
        return nullptr;
    }
    auto& table = process->GetPageTable().GetBasePageTable().GetImpl();
    if (!table.entries.data()) return nullptr;
    auto code = CodeFor(process);
    if (!code) {
        LOG_WARNING(Core_ARM, "Hinoki cpu: no code memory for core {}, the old way is used", core_index);
        return nullptr;
    }
    return std::make_unique<ArmDirect64>(system, process, core_index, std::move(code), table);
}

} // namespace Core

#else

namespace Core {
std::unique_ptr<ArmInterface> MakeArmDirect64(System&, Kernel::KProcess*, std::size_t) {
    return nullptr;
}
} // namespace Core

#endif
