// SPDX-License-Identifier: GPL-3.0-or-later
// Hinoki: runs 64-bit Switch code on 64-bit ARM almost as it is.
//
// The Switch and the phone have the same instruction set. Dynarmic still takes every instruction apart, and loads
// and stores the game's registers around each short run of code. Here they stay in the processor's own registers:
// instructions that only touch registers are copied, and only memory accesses, jumps and system instructions are
// written anew.
//
// Where things are while the game's code runs:
//   x0-x15, x19-x25, x29, x30, v0-v31, NZCV, FPCR, FPSR   the game's own
//   x16, x17      free for the rewritten instructions
//   x18           never touched (Apple reserves it)
//   x26           the host's address of a few accesses in a row (see Group)
//   x27           the page table (see DirectTables)
//   x28           the game's SP
//   SP            the Frame below: the game's x16, x17, x18, x26, x27, x28 and a few values
#pragma once

#include <atomic>
#include <cstddef>
#include <cstdint>
#include <memory>
#include <mutex>
#include <optional>
#include <unordered_map>
#include <utility>
#include <vector>

namespace Hinoki {

/// What the game sees of the processor. Whole whenever C++ runs.
struct DirectState {
    std::uint64_t x[31]{};
    std::uint64_t sp{};
    std::uint64_t pc{};
    std::uint32_t nzcv{};
    std::uint32_t fpcr{};
    std::uint32_t fpsr{};
    std::atomic<std::uint32_t> halt{0}; ///< anything but 0: stop at the next loop or jump (2: changed code)
    std::uint64_t tpidr{};
    std::uint64_t tpidrro{};
    std::uint64_t exclusive_address{~0ULL};
    std::uint64_t exclusive_value[2]{};
    std::uint64_t stop{};
    alignas(16) std::uint64_t v[32][2]{}; ///< last: the others are reached with short offsets
};

/// Memory: the emulator's own page table, one entry for each 4 KiB page. An entry is (host address - guest address)
/// in the low 56 bits and 0 where nothing is mapped. The top byte is for the emulator: the processor ignores it in
/// addresses. Bit 63 marks pages whose stores have to go the slow way (the GPU has a copy).
/// The jump tables of the cores lie right before the page table: each core has its own.
struct DirectTables {
    static constexpr unsigned MarkedBit = 63;
    static constexpr unsigned JumpBits = 17;
    static constexpr std::size_t Jumps = std::size_t{1} << JumpBits;
    static constexpr std::size_t Cores = 4;
    static constexpr std::size_t Front = Jumps * 2 * Cores; ///< entries before the page table (two for a jump)
};

enum class DirectStop : std::uint32_t {
    None = 0,
    Halted = 1,   ///< DirectState::halt was set
    Svc = 2,      ///< pc is after the instruction, the number is in svc()
    Unknown = 3,  ///< pc is at an instruction for somebody else
    NoCode = 4,   ///< pc is where no code can be read
};

struct DirectCallbacks {
    virtual ~DirectCallbacks() = default;
    virtual std::optional<std::uint32_t> ReadCode(std::uint64_t address) = 0;
    /// At most 16 bytes within one page
    virtual void Read(std::uint64_t address, void* data, std::size_t size) = 0;
    virtual void Write(std::uint64_t address, const void* data, std::size_t size) = 0;
    /// Compare and swap, 1 to 16 bytes
    virtual bool Swap(std::uint64_t address, const void* expected, const void* data, std::size_t size) = 0;
    virtual std::uint64_t Ticks() = 0;
    virtual void InvalidateCode(std::uint64_t address, std::size_t size) = 0;
    /// Around every change to the code memory (macOS: this thread may write it, or run it)
    virtual void Writing(bool) {}
};

class DirectJit;

/// The memory for code, and what is in it. One for all cores of a game: what one of them has made, the others run
/// too. (Each used to have its own. A core with a small one filled it several times a second, and made everything
/// again each time.) Code never changes under a core that may be running it, but for jumps, which become other
/// jumps; memory is only used again when every core has left it.
class DirectCode {
public:
    /// The same memory, seen twice where the system wants that
    DirectCode(std::uint8_t* write_, const std::uint8_t* execute_, std::size_t size_)
        : write{write_}, execute{execute_}, size{size_} {}

    /// The code in this range may have changed. From any thread, also while the game runs
    void Invalidate(std::uint64_t address, std::size_t size);
    std::size_t Used() const { return used.load(std::memory_order_relaxed); }

private:
    friend class DirectJit;
    using Page = std::unique_ptr<std::uint32_t[]>;

    std::uint8_t* const write;
    const std::uint8_t* const execute;
    const std::size_t size;

    // Changed with the lock only
    std::mutex lock;
    std::atomic<std::size_t> used{0};
    std::size_t fixed = 0;
    std::unordered_map<std::uint64_t, Page> pages; ///< code offset of each compiled instruction
    std::vector<DirectJit*> cores;
    std::atomic<std::uint64_t> generation{1}; ///< counts up when all code so far is not to be used any more
    std::atomic<bool> dropping{false};        ///< a core waits for the others to leave the memory

    std::mutex changes_lock; // (also held to look at cores)
    std::vector<std::pair<std::uint64_t, std::uint64_t>> changes; ///< first and last page
    std::atomic<bool> changed{false};

    std::uint32_t enter = 0, leave = 0, slow_call = 0, light_call = 0, link_call = 0, miss_call = 0;
};

class DirectJit {
public:
    struct Config {
        DirectCallbacks* callbacks{};
        std::uint64_t* pages{}; ///< the page table, with DirectTables::Front writable entries before it
        unsigned page_bits = 27; ///< log2 of its entries
        bool slow_loads = false; ///< loads from marked pages go the slow way too
        unsigned core{};
        DirectCode* code{};
    };

    explicit DirectJit(const Config& config);
    ~DirectJit();

    DirectStop Run();
    std::uint32_t svc() const { return svc_number; }

    /// Safe from any thread for halt, everything else only while Run is not running
    DirectState state;

    /// For all cores, see DirectCode
    void Invalidate(std::uint64_t address, std::size_t size) { code.Invalidate(address, size); }
    void Clear() { Invalidate(0, ~std::size_t{0}); }

    struct Statistics {
        std::uint64_t instructions = 0, bytes = 0; ///< of the game, and what they became
        std::uint64_t ns = 0; ///< spent on making code
        std::uint64_t compiled = 0, clears = 0, changes = 0, misses = 0, slow = 0, unknown = 0, again = 0;
        std::uint64_t marked = 0, clock = 0; ///< of the slow ones: memory the GPU has a copy of, and the time
    } statistics;

    // For the code itself
    std::uint64_t Slow(const std::uint32_t* data);
    void Light(std::uint64_t address, std::uint32_t access, std::uint64_t* frame);
    const std::uint8_t* Resolve(std::uint64_t pc, std::uint64_t site);

private:
    struct Unit;
    friend struct Unit;
    friend class DirectCode;
    using Lock = std::unique_lock<std::mutex>;

    const std::uint8_t* Find(std::uint64_t pc) const;
    const std::uint8_t* Compile(std::uint64_t pc, Lock& lock);
    const std::uint8_t* Piece(std::uint64_t pc, std::size_t limit, std::vector<std::uint32_t*>& made, bool& too_long);
    const std::uint8_t* Enter(std::uint64_t pc);
    void Prepare();
    void WaitForTurn(Lock& lock);
    void CatchUp();
    void Remember(std::uint64_t pc, const std::uint8_t* at);
    void StartOver(Lock& lock);
    void ApplyChanges();
    void Flush(std::size_t from, std::size_t to);

    Config conf;
    DirectCode& code;
    std::atomic<bool> inside{false}; ///< this core may be running code from the memory
    std::uint64_t seen = 0;          ///< the generation that the jump table is from
    std::uint32_t svc_number = 0;
    std::uint64_t* jumps = nullptr; ///< this core's jump table: the game's address and the code's, by JumpIndex
};

} // namespace Hinoki
