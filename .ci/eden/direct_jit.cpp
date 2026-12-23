// SPDX-License-Identifier: GPL-3.0-or-later
// Hinoki: see direct_jit.h

#include "direct_jit.h"

#include <algorithm>
#include <array>
#include <chrono>
#include <cstdlib>
#include <cstring>
#include <thread>

#ifdef __APPLE__
#include <libkern/OSCacheControl.h>
#endif

namespace Hinoki {
namespace {

using u8 = std::uint8_t;
using u32 = std::uint32_t;
using u64 = std::uint64_t;
using s64 = std::int64_t;

// ---- The frame on the stack while the game's code runs ----
enum Frame : u32 {
    F_SPILL = 0, // the game's x16, x17, x18, x26, x27, x28
    F_T0 = 48,
    F_T1 = 56,
    F_T2 = 64,
    F_EXCLUSIVE = 72, // the address, then the value
    F_VALUE = 80,
    F_STATE = 96,
    F_HALT = 104,
    F_JIT = 112,
    F_TPIDR = 120,
    F_TPIDRRO = 128,
    F_FPCR = 136, // C++'s own
    F_BORROWED = 144, // two of the game's registers that hold the base of a group for a moment
    F_NEAR = 160,
    F_LR = 168, // the game's x30 during a Light call
    F_GUEST_FPCR = 176,
    F_NZCV = 184,
    F_JUMPS = 192, // the core's jump table
    F_SIZE = 208,
};
constexpr u32 SavedSize = 160;
constexpr u32 Tables = 27, GuestSp = 28, Near = 26;

constexpr bool Spilled(u32 r) { return r == 16 || r == 17 || r == 18 || (r >= 26 && r <= 28); }
constexpr u32 Slot(u32 r) { return r <= 18 ? (r - 16) * 8 : (r - 26) * 8 + 24; }

// ---- Instructions ----
constexpr u32 LdrX(u32 t, u32 n, u32 off) { return 0xF9400000 | (off / 8) << 10 | n << 5 | t; }
constexpr u32 StrX(u32 t, u32 n, u32 off) { return 0xF9000000 | (off / 8) << 10 | n << 5 | t; }
constexpr u32 LdrW(u32 t, u32 n, u32 off) { return 0xB9400000 | (off / 4) << 10 | n << 5 | t; }
constexpr u32 StrW(u32 t, u32 n, u32 off) { return 0xB9000000 | (off / 4) << 10 | n << 5 | t; }
constexpr u32 LdpX(u32 t, u32 t2, u32 n, u32 off) { return 0xA9400000 | (off / 8 & 0x7F) << 15 | t2 << 10 | n << 5 | t; }
constexpr u32 StpX(u32 t, u32 t2, u32 n, u32 off) { return 0xA9000000 | (off / 8 & 0x7F) << 15 | t2 << 10 | n << 5 | t; }
constexpr u32 LdpD(u32 t, u32 t2, u32 n, u32 off) { return 0x6D400000 | (off / 8 & 0x7F) << 15 | t2 << 10 | n << 5 | t; }
constexpr u32 StpD(u32 t, u32 t2, u32 n, u32 off) { return 0x6D000000 | (off / 8 & 0x7F) << 15 | t2 << 10 | n << 5 | t; }
constexpr u32 LdpQ(u32 t, u32 t2, u32 n, u32 off) { return 0xAD400000 | (off / 16 & 0x7F) << 15 | t2 << 10 | n << 5 | t; }
constexpr u32 StpQ(u32 t, u32 t2, u32 n, u32 off) { return 0xAD000000 | (off / 16 & 0x7F) << 15 | t2 << 10 | n << 5 | t; }
constexpr u32 AddI(u32 d, u32 n, u32 imm) { return 0x91000000 | imm << 10 | n << 5 | d; }
constexpr u32 AddI12(u32 d, u32 n, u32 imm) { return 0x91400000 | imm << 10 | n << 5 | d; }
constexpr u32 SubI(u32 d, u32 n, u32 imm) { return 0xD1000000 | imm << 10 | n << 5 | d; }
constexpr u32 SubI12(u32 d, u32 n, u32 imm) { return 0xD1400000 | imm << 10 | n << 5 | d; }
constexpr u32 AddR(u32 d, u32 n, u32 m) { return 0x8B000000 | m << 16 | n << 5 | d; }
constexpr u32 AddExt(u32 d, u32 n, u32 m, u32 option, u32 shift) { return 0x8B200000 | m << 16 | option << 13 | shift << 10 | n << 5 | d; }
constexpr u32 EorR(u32 d, u32 n, u32 m) { return 0xCA000000 | m << 16 | n << 5 | d; }
constexpr u32 EorLsr(u32 d, u32 n, u32 m, u32 shift) { return 0xCA400000 | m << 16 | shift << 10 | n << 5 | d; }
constexpr u32 MovR(u32 d, u32 m) { return 0xAA0003E0 | m << 16 | d; }
constexpr u32 MovZ(u32 d, u32 imm, u32 hw) { return 0xD2800000 | hw << 21 | imm << 5 | d; }
constexpr u32 MovK(u32 d, u32 imm, u32 hw) { return 0xF2800000 | hw << 21 | imm << 5 | d; }
constexpr u32 MovN(u32 d, u32 imm) { return 0x92800000 | imm << 5 | d; }
constexpr u32 Ubfx(u32 d, u32 n, u32 lsb, u32 width) { return 0xD3400000 | lsb << 16 | (lsb + width - 1) << 10 | n << 5 | d; }
constexpr u32 AddShifted(u32 d, u32 n, u32 m, u32 shift) { return 0x8B000000 | m << 16 | shift << 10 | n << 5 | d; }
constexpr u32 LdrIndexed(u32 t, u32 n, u32 m) { return 0xF8607800 | m << 16 | n << 5 | t; }
constexpr u32 Br(u32 n) { return 0xD61F0000 | n << 5; }
constexpr u32 Ret(u32 n) { return 0xD65F0000 | n << 5; }
constexpr u32 Blr(u32 n) { return 0xD63F0000 | n << 5; }

template <class T>
u32 At(T DirectState::*member) {
    static const DirectState probe{};
    return static_cast<u32>(reinterpret_cast<const char*>(&(probe.*member)) - reinterpret_cast<const char*>(&probe));
}

constexpr u32 Bits(u32 v, u32 high, u32 low) { return v >> low & ((1u << (high - low + 1)) - 1); }
constexpr s64 Signed(u64 v, u32 bits) { return static_cast<s64>(v << (64 - bits)) >> (64 - bits); }

// ---- Loads and stores ----
struct Access {
    enum Kind : u8 { None, Prefetch, Single, Pair, Literal, Structures, OneStructure, Ordered, LoadExclusive, StoreExclusive };
    enum Mode : u8 { Offset, Post, Pre, Register };
    Kind kind = None;
    Mode mode = Offset;
    bool load = false, vector = false, acquire = false, pair = false;
    u8 size = 0;     // log2 of the bytes of one register (one element for structures)
    u8 sign = 0;     // 1: to 64 bits, 2: to 32 bits
    u32 bytes = 0;   // in all
    s64 offset = 0;  // Offset, Post and Pre
    u32 t = 0, t2 = 0, n = 0, m = 0, s = 0, option = 0, shift = 0;
    u32 plain = 0;   // the same access with [x17]
};

Access Decode(u32 i) {
    Access a;
    a.t = i & 31;
    a.n = Bits(i, 9, 5);
    a.m = Bits(i, 20, 16);
    a.t2 = Bits(i, 14, 10);
    a.vector = i >> 26 & 1;
    const u32 top = i >> 30;
    if ((i & 0x3F000000) == 0x08000000) {
        const bool o2 = i >> 23 & 1, l = i >> 22 & 1, o1 = i >> 21 & 1;
        a.vector = false;
        a.size = static_cast<u8>(top);
        a.load = l;
        a.acquire = i >> 15 & 1;
        a.s = a.m;
        a.bytes = 1u << top;
        if (o2) {
            if (!o1) {
                a.kind = Access::Ordered;
                a.plain = (i & ~(31u << 5)) | 17 << 5;
            }
            return a;
        }
        if (o1) {
            if (top < 2) return a;
            a.pair = true;
            a.bytes *= 2;
        }
        a.kind = l ? Access::LoadExclusive : Access::StoreExclusive;
        return a;
    }
    if ((i & 0xBFBF0000) == 0x0C000000 || (i & 0xBFA00000) == 0x0C800000) {
        const u32 op = Bits(i, 15, 12);
        const u32 registers = op == 0 || op == 2 ? 4 : op == 4 || op == 6 ? 3 : op == 7 ? 1 : op == 8 || op == 10 ? 2 : 0;
        if (!registers) return a;
        a.kind = Access::Structures;
        a.load = i >> 22 & 1;
        a.size = static_cast<u8>(Bits(i, 11, 10));
        a.bytes = registers * (i >> 30 & 1 ? 16 : 8);
        a.mode = i >> 23 & 1 ? Access::Post : Access::Offset;
        a.plain = (i & ~(1u << 23 | 31u << 16 | 31u << 5)) | 17 << 5;
        return a;
    }
    if ((i & 0xBF9F0000) == 0x0D000000 || (i & 0xBF800000) == 0x0D800000) {
        const u32 scale = Bits(i, 15, 14), elements = ((i >> 13 & 1) << 1 | (i >> 21 & 1)) + 1;
        u32 size = scale;
        if (scale == 3) size = Bits(i, 11, 10);
        else if (scale == 2 && (i >> 10 & 1)) size = 3;
        a.kind = Access::OneStructure;
        a.load = i >> 22 & 1;
        a.size = static_cast<u8>(size);
        a.bytes = elements << size;
        a.mode = i >> 23 & 1 ? Access::Post : Access::Offset;
        a.plain = (i & ~(1u << 23 | 31u << 16 | 31u << 5)) | 17 << 5;
        return a;
    }
    if ((i & 0x3B000000) == 0x18000000) {
        a.kind = Access::Literal;
        a.load = true;
        a.offset = Signed(Bits(i, 23, 5), 19) * 4;
        if (!a.vector) {
            if (top == 3) a.kind = Access::Prefetch;
            a.size = top == 1 ? 3 : 2;
            a.sign = top == 2 ? 1 : 0;
            a.plain = (top == 0 ? 0xB9400000 : top == 1 ? 0xF9400000 : 0xB9800000) | 17 << 5 | a.t;
        } else {
            if (top == 3) a.kind = Access::None;
            a.size = static_cast<u8>(top + 2);
            a.plain = (top == 0 ? 0xBD400000 : top == 1 ? 0xFD400000 : 0x3DC00000) | 17 << 5 | a.t;
        }
        a.bytes = 1u << a.size;
        return a;
    }
    if ((i & 0x3A000000) == 0x28000000) {
        const u32 mode = Bits(i, 24, 23);
        a.load = i >> 22 & 1;
        if (top == 3 || (top == 1 && !a.vector && (!a.load || mode == 0))) return a;
        a.kind = Access::Pair;
        a.pair = true;
        a.size = static_cast<u8>(a.vector ? top + 2 : top == 2 ? 3 : 2);
        a.sign = !a.vector && top == 1 ? 1 : 0;
        a.bytes = 2u << a.size;
        a.offset = Signed(Bits(i, 21, 15), 7) * (1 << a.size);
        a.mode = mode == 1 ? Access::Post : mode == 3 ? Access::Pre : Access::Offset;
        a.plain = (i & 0xC4407C1F) | 0x29000000 | 17 << 5;
        return a;
    }
    const bool unsigned_offset = (i & 0x3B000000) == 0x39000000;
    if (!unsigned_offset && (i & 0x3B000000) != 0x38000000) return a;
    const u32 opc = Bits(i, 23, 22), low = Bits(i, 11, 10);
    if (!unsigned_offset && (i >> 21 & 1) && low != 2) return a; // (atomics the Switch does not have)
    if (a.vector) {
        if (opc >= 2 && top != 0) return a;
        a.size = static_cast<u8>(opc >= 2 ? 4 : top);
        a.load = opc & 1;
    } else {
        a.size = static_cast<u8>(top);
        a.load = opc != 0;
        a.sign = opc == 2 ? 1 : opc == 3 ? 2 : 0;
        if (top == 3 && opc >= 2) {
            a.kind = opc == 2 ? Access::Prefetch : Access::None;
            return a;
        }
        if (top == 2 && opc == 3) return a;
    }
    a.kind = Access::Single;
    a.bytes = 1u << a.size;
    a.plain = (i & 0xC4C0001F) | 0x39000000 | 17 << 5;
    if (unsigned_offset) {
        a.offset = static_cast<s64>(Bits(i, 21, 10)) << a.size;
    } else if (i >> 21 & 1) {
        a.mode = Access::Register;
        a.option = Bits(i, 15, 13);
        a.shift = i >> 12 & 1 ? a.size : 0;
        if (!(a.option & 2)) a.kind = Access::None;
    } else {
        a.offset = Signed(Bits(i, 20, 12), 9);
        a.mode = low == 1 ? Access::Post : low == 3 ? Access::Pre : Access::Offset;
    }
    return a;
}

u64 JumpIndex(u64 pc) {
    return ((pc ^ (pc >> DirectTables::JumpBits)) >> 2) & (DirectTables::Jumps - 1);
}
constexpr u64 NoPc = ~0ULL;

} // namespace

// ---- One stretch of the game's code ----
struct DirectJit::Unit {
    enum Range : u8 { B26, B19, B14 };
#ifdef HINOKI_TEST_SHORT // (as if TBZ did not reach far: tries out what happens then)
    static constexpr int Near14 = 1 << 8;
#else
    static constexpr int Near14 = 1 << 13;
#endif
    struct Jump {
        u32 at;
        Range range;
        u64 target;
    };
    struct SlowPath {
        u32 insn;
        u64 pc;
        u32 resume;
        std::array<u32, 3> at;
        std::array<Range, 3> range;
        u32 count;
    };
    // An ordinary load or store that needs C++: its own small call, which only does the access itself
    struct LightPath {
        u32 insn;
        u64 pc;
        u32 resume;
        std::array<u32, 3> at;
        std::array<Range, 3> range;
        u32 count;
    };
    struct Stop {
        u32 at;
        u64 pc;
    };
    // A call leaves its return address in the processor's own list, so that returns are foreseen. The game's
    // return address is set on the way, out of line: the code after the call has to follow the BL
    struct Call {
        u32 at;
        u64 pc;     // of the call
        u64 target; // 0: in X17
    };
    struct Miss {
        u32 at;
        u32 n;
        u64 pc;
        bool link;
    };

    DirectJit& j;
    DirectCode& k;
    std::vector<Jump> jumps;
    std::vector<SlowPath> slows;
    std::vector<LightPath> lights;
    std::vector<Stop> stops;
    std::vector<Call> calls;
    std::vector<Miss> misses;

    bool too_long = false;

    explicit Unit(DirectJit& jit) : j{jit}, k{jit.code} {}

    u32 Here() const { return static_cast<u32>(k.used); }
    u32 Emit(u32 insn) {
        const u32 at = Here();
        std::memcpy(k.write + at, &insn, 4);
        k.used.store(at + 4, std::memory_order_relaxed);
        return at;
    }
    void Patch(u32 at, Range range, u32 to) {
        u32 insn;
        std::memcpy(&insn, k.write + at, 4);
        const std::int32_t words = (static_cast<std::int32_t>(to) - static_cast<std::int32_t>(at)) / 4;
        const std::int32_t limit = range == B26 ? 1 << 25 : range == B19 ? 1 << 18 : Near14;
        if (words >= limit || words < -limit) {
            too_long = true; // (Compile starts again with a shorter piece)
            return;
        }
        if (range == B26) insn = (insn & ~0x3FFFFFFu) | (static_cast<u32>(words) & 0x3FFFFFF);
        else if (range == B19) insn = (insn & ~(0x7FFFFu << 5)) | (static_cast<u32>(words) & 0x7FFFF) << 5;
        else insn = (insn & ~(0x3FFFu << 5)) | (static_cast<u32>(words) & 0x3FFF) << 5;
        std::memcpy(k.write + at, &insn, 4);
    }
    static bool Reaches(u32 at, Range range, u32 to) {
        const s64 words = (static_cast<s64>(to) - static_cast<s64>(at)) / 4;
        const s64 limit = range == B26 ? 1 << 25 : range == B19 ? 1 << 18 : Near14;
        return words < limit && words >= -limit;
    }
    void BranchTo(u32 to) { Patch(Emit(0x14000000), B26, to); }

    void Constant(u32 d, u64 value) {
        bool first = true;
        for (u32 hw = 0; hw < 4; hw++) {
            const u32 part = static_cast<u32>(value >> (hw * 16)) & 0xFFFF;
            if (!part) continue;
            Emit(first ? MovZ(d, part, hw) : MovK(d, part, hw));
            first = false;
        }
        if (first) Emit(MovZ(d, 0, 0));
    }
    // A register of the game is set to a constant
    void SetGuest(u32 r, u64 value) {
        if (r == 31) return;
        Constant(Spilled(r) ? 16 : r, value);
        if (Spilled(r)) Emit(StrX(16, 31, Slot(r)));
    }
    void Leave(u64 pc, DirectStop why, u32 extra = 0) {
        Constant(16, pc);
        Emit(MovZ(17, static_cast<u32>(why) | (extra & 0xFF) << 8, 0));
        if (extra >> 8) Emit(MovK(17, extra >> 8, 1));
        BranchTo(k.leave);
    }
    void HaltCheck(u64 pc) {
        Emit(LdrX(17, 31, F_HALT));
        Emit(LdrW(17, 17, 0));
        stops.push_back({Emit(0x35000000 | 17), pc}); // CBNZ W17
    }

    // Copies an instruction. fields: where registers of the game are named (bit positions)
    enum Role : u8 { Src = 1, Dst = 2, Both = 3, Sp = 4 };
    struct Field {
        u8 bit;
        u8 role;
    };
    static bool IsOnlyWritten(u32 insn, std::initializer_list<Field> fields, u32 r) {
        for (const Field& f : fields) {
            if ((insn >> f.bit & 31) == r && (f.role & Src)) return false;
        }
        return true;
    }
    void Copy(u32 insn, std::initializer_list<Field> fields) {
        std::array<u32, 4> guests{}, hosts{};
        u32 count = 0, mentioned = 0;
        u32 stores = 0; // which of them are written
        for (const Field& f : fields) mentioned |= 1u << (insn >> f.bit & 31);
        int borrowed = -1;
        bool shared = false;
        for (const Field& f : fields) {
            const u32 r = insn >> f.bit & 31;
            if (r == 31) {
                if (f.role & Sp) insn = (insn & ~(31u << f.bit)) | GuestSp << f.bit;
                continue;
            }
            if (!Spilled(r)) continue;
            u32 k = 0;
            while (k < count && guests[k] != r) k++;
            if (k == count) {
                guests[k] = r;
                if (count < 2) {
                    hosts[k] = 16 + count;
                } else if (!shared && IsOnlyWritten(insn, fields, guests[0])) {
                    shared = true; // the result may take the place of something that was read
                    hosts[k] = hosts[0];
                } else if (borrowed < 0) {
                    u32 b = 0;
                    while (mentioned >> b & 1) b++;
                    borrowed = static_cast<int>(b);
                    Emit(StrX(b, 31, F_T2));
                    hosts[k] = b;
                } else {
                    std::abort();
                }
                count++;
                // (loaded for reading, whichever field comes first)
                bool read = false;
                for (const Field& g : fields) read |= (insn >> g.bit & 31) == r && (g.role & Src);
                if (read) Emit(LdrX(hosts[k], 31, Slot(r)));
            }
            if (f.role & Dst) stores |= 1u << k;
        }
        u32 out = insn;
        for (const Field& f : fields) {
            const u32 r = insn >> f.bit & 31;
            for (u32 k = 0; k < count; k++) {
                if (guests[k] == r && !IsGuestSp(insn, f, r)) out = (out & ~(31u << f.bit)) | hosts[k] << f.bit;
            }
        }
        Emit(out);
        for (u32 k = 0; k < count; k++) {
            if (stores >> k & 1) Emit(StrX(hosts[k], 31, Slot(guests[k])));
        }
        if (borrowed >= 0) Emit(LdrX(static_cast<u32>(borrowed), 31, F_T2));
    }
    u32 sp_fields = 0; // set by CopySp for the instruction at hand: fields that name the SP
    bool IsGuestSp(u32, const Field& f, u32) const { return sp_fields >> f.bit & 1; }
    void CopyAny(u32 insn, std::initializer_list<Field> fields) {
        sp_fields = 0;
        for (const Field& f : fields) {
            if ((insn >> f.bit & 31) == 31 && (f.role & Sp)) sp_fields |= 1u << f.bit;
        }
        Copy(insn, fields);
        sp_fields = 0;
    }

    // x17 = host address - guest address of the page of v. The slow path when there is none.
    void Translate(u32 v, bool write, u32 bytes, SlowPath& slow) {
        if (bytes > 1) { // across the end of a page?
            Emit(AddI(17, v, bytes - 1));
            Emit(EorR(17, 17, v));
            AddSlow(slow, Emit(0x37000000 | 12 << 19 | 17), B14); // TBNZ X17, #12
        }
        Emit(Ubfx(17, v, 12, j.conf.page_bits));
        Emit(LdrIndexed(17, Tables, 17));
        AddSlow(slow, Emit(0xB4000000 | 17), B19); // CBZ X17
        if (write || j.conf.slow_loads) AddSlow(slow, Emit(0xB7000000 | (DirectTables::MarkedBit & 31) << 19 | 17), B14); // TBNZ
    }
    static void AddSlow(SlowPath& slow, u32 at, Range range) {
        slow.at[slow.count] = at;
        slow.range[slow.count++] = range;
    }
    void AlwaysSlow(u32 insn, u64 pc) {
        SlowPath slow{insn, pc, 0, {}, {}, 0};
        AddSlow(slow, Emit(0x14000000), B26);
        slow.resume = Here();
        slows.push_back(slow);
    }
    // Base register: x28 for the SP, x16 (loaded) for one that lives in the frame
    u32 Base(u32 n) {
        if (n == 31) return GuestSp;
        if (!Spilled(n)) return n;
        Emit(LdrX(16, 31, Slot(n)));
        return 16;
    }
    void AddOffset(u32 d, u32 n, s64 offset) {
        const bool minus = offset < 0;
        const u64 amount = static_cast<u64>(minus ? -offset : offset);
        const u32 high = static_cast<u32>(amount >> 12), low = static_cast<u32>(amount & 0xFFF);
        if (high) Emit(minus ? SubI12(d, n, high) : AddI12(d, n, high));
        if (low || !high) Emit(minus ? SubI(d, high ? d : n, low) : AddI(d, high ? d : n, low));
    }
    void WriteBack(const Access& a) {
        if (a.mode != Access::Post && a.mode != Access::Pre) return;
        const u32 base = Base(a.n);
        if (a.kind == Access::Structures || a.kind == Access::OneStructure) {
            if (a.m == 31) {
                AddOffset(base, base, a.bytes);
            } else {
                u32 m = a.m;
                if (Spilled(m)) {
                    Emit(LdrX(17, 31, Slot(m)));
                    m = 17;
                }
                Emit(AddR(base, base, m));
            }
        } else {
            AddOffset(base, base, a.offset);
        }
        if (Spilled(a.n)) Emit(StrX(16, 31, Slot(a.n)));
    }

    // Where an ordinary access goes: in the base register itself or in x16
    u32 Address(const Access& a, u64 pc) {
        if (a.kind == Access::Literal) {
            Constant(16, pc + static_cast<u64>(a.offset));
            return 16;
        }
        const u32 v = Base(a.n);
        if (a.mode == Access::Register) {
            u32 m = a.m;
            if (Spilled(m)) {
                Emit(LdrX(17, 31, Slot(m)));
                m = 17;
            }
            Emit(AddExt(16, v, m, a.option, a.shift));
            return 16;
        }
        if (a.mode != Access::Post && a.offset != 0) {
            AddOffset(16, v, a.offset);
            return 16;
        }
        return v;
    }
    static bool IsLight(const Access& a) {
        return a.kind == Access::Single || a.kind == Access::Pair || a.kind == Access::Literal;
    }
    static u32 Describe(const Access& a) {
        return a.t | a.t2 << 5 | static_cast<u32>(a.size) << 10 | static_cast<u32>(a.sign) << 13 | static_cast<u32>(a.load) << 15 |
               static_cast<u32>(a.vector) << 16 | static_cast<u32>(a.pair) << 17;
    }
    void EmitLights() {
        for (const LightPath& light : lights) {
            for (u32 k = 0; k < light.count; k++) Patch(light.at[k], light.range[k], Here());
            const Access a = Decode(light.insn);
            const u32 v = Address(a, light.pc);
            if (v != 16) Emit(MovR(16, v));
            Emit(StrX(30, 31, F_LR));
            Patch(Emit(0x94000000), B26, k.light_call);
            Emit(LdrX(30, 31, F_LR));
            BranchTo(light.resume);
            Emit(Describe(a));
        }
    }

    bool Memory(u32 insn, u64 pc) {
        const Access a = Decode(insn);
        if (a.kind == Access::None) return false;
        if (a.kind == Access::Prefetch) return true;
        SlowPath slow{insn, pc, 0, {}, {}, 0};
        if (a.kind == Access::LoadExclusive) {
            if (a.pair || a.t == 31) {
                AlwaysSlow(insn, pc);
                return true;
            }
            const u32 v = Base(a.n);
            Translate(v, false, 1, slow);
            Emit(AddR(17, 17, v));
            if (v == 16) {
                Emit(StrX(16, 31, F_EXCLUSIVE));
            } else {
                Emit(StrX(v, 31, F_EXCLUSIVE));
            }
            const u32 t = Spilled(a.t) ? 16 : a.t;
            Emit((a.acquire ? 0x08DFFC00u : 0x39400000u) | static_cast<u32>(a.size) << 30 | 17 << 5 | t);
            Emit(StrX(t, 31, F_VALUE));
            if (t == 16) Emit(StrX(16, 31, Slot(a.t)));
        } else if (a.kind == Access::StoreExclusive) {
            if (a.pair || Spilled(a.s) || a.s == 31 || Spilled(a.t)) {
                AlwaysSlow(insn, pc);
                return true;
            }
            const u32 v = Base(a.n);
            Emit(LdrX(17, 31, F_EXCLUSIVE));
            Emit(EorR(17, 17, v));
            const u32 other = Emit(0xB5000000 | 17); // CBNZ X17
            Translate(v, true, 1, slow);
            Emit(AddR(17, 17, v));
            Emit(LdrX(16, 31, F_VALUE));
            Emit(0x08E0FC00 | static_cast<u32>(a.size) << 30 | 16 << 16 | 17 << 5 | a.t); // CASAL
            Emit(LdrX(a.s, 31, F_VALUE));
            Emit(EorR(a.s, a.s, 16));
            const u32 same = Emit(0xB4000000 | a.s); // CBZ
            Patch(other, B19, Here());
            Emit(MovZ(a.s, 1, 0));
            Patch(same, B19, Here());
            Emit(MovN(17, 0));
            Emit(StrX(17, 31, F_EXCLUSIVE));
        } else {
            const u32 v = Address(a, pc);
            const bool aligned = a.n == 31 && a.kind != Access::Literal && a.mode != Access::Register && a.bytes <= 16 &&
                                 (a.mode == Access::Post || a.offset % a.bytes == 0);
            Translate(v, !a.load, aligned ? 1 : a.bytes, slow);
            const bool st = !a.vector && Spilled(a.t), st2 = !a.vector && a.kind == Access::Pair && Spilled(a.t2);
            if (a.kind == Access::Single && !st) {
                Emit((insn & 0xC4C0001F) | 0x38206800 | v << 16 | 17 << 5); // [x17, v]
            } else {
                Emit(AddR(17, 17, v));
                u32 access = a.plain;
                int borrowed = -1;
                const auto name = [&](u32 bit, u32 r) { access = (access & ~(31u << bit)) | r << bit; };
                if (a.load) {
                    if (st) name(0, 16);
                    if (st2) name(10, st ? 17 : 16);
                } else {
                    if (st) {
                        name(0, 16);
                        Emit(LdrX(16, 31, Slot(a.t)));
                    }
                    if (st2) {
                        u32 r = 16;
                        if (st) {
                            borrowed = 0;
                            r = 0;
                            Emit(StrX(0, 31, F_T2));
                        }
                        name(10, r);
                        Emit(LdrX(r, 31, Slot(a.t2)));
                    }
                }
                Emit(access);
                if (a.load) {
                    if (st) Emit(StrX(16, 31, Slot(a.t)));
                    if (st2) Emit(StrX(st ? 17 : 16, 31, Slot(a.t2)));
                }
                if (borrowed >= 0) Emit(LdrX(0, 31, F_T2));
            }
            if (IsLight(a)) {
                lights.push_back({insn, pc, Here(), slow.at, slow.range, slow.count});
                WriteBack(a);
                return true;
            }
            if (a.kind != Access::Ordered) WriteBack(a);
        }
        slow.resume = Here();
        slows.push_back(slow);
        return true;
    }

    // ---- Groups: several accesses near one register, looked up in the page table once ----
    // The fields of a structure or the stack are read and written in rows. The first access of such a row checks
    // that all of it lies in one page that can be used directly, and keeps the host's address; the others are
    // then the game's own instructions with that register. If the check fails, the rest of the straight run of
    // instructions is done one by one, out of line.
    struct Group {
        u32 n;             // the game's base register
        s64 low, high;     // bytes, seen from the register's value at the first access
        u32 first, last;   // which instructions
        u32 count = 0;
        bool stores = false;
        int host = -1;     // the register for it, -1: none
        int slot = -1;     // where the game's value of that one waits, -1: it is ours
    };
    struct Member {
        int group = -1;
        s64 offset = 0; // from where the register was when its group's count began
    };
    struct ColdStart {
        u32 at;
        Range range;
        u32 index;
        std::array<std::int8_t, 2> restore; // what waits in the two slots
    };
    struct ColdRun {
        u64 pc;
        std::vector<u32> code;
        std::vector<ColdStart> starts;
        u32 end;
    };
    std::vector<ColdRun> colds;
    std::size_t cold_size = 0;

    static u32 Written(u32 i, const Access& a) { // the game's registers that change (bit 31: SP), rather too many
        const u32 op = Bits(i, 28, 25);
        if ((op & 0b0101) == 0b0100) {
            u32 mask = 0;
            if (a.load && !a.vector && a.kind != Access::Structures && a.kind != Access::OneStructure) {
                mask |= 1u << a.t;
                if (a.pair) mask |= 1u << a.t2;
            }
            if (a.kind == Access::StoreExclusive) mask |= 1u << a.s;
            if (a.mode == Access::Post || a.mode == Access::Pre) mask |= 1u << a.n;
            return mask;
        }
        return 1u << (i & 31); // (also where that names a vector or nothing)
    }
    static u32 Mentioned(u32 i) {
        return 1u << (i & 31) | 1u << Bits(i, 9, 5) | 1u << Bits(i, 14, 10) | 1u << Bits(i, 20, 16);
    }
    static bool CanJoin(const Access& a) {
        if (a.mode == Access::Register) return false;
        return a.kind == Access::Single || a.kind == Access::Pair || a.kind == Access::Ordered || a.kind == Access::Structures ||
               a.kind == Access::OneStructure;
    }
    // At a host address: the register plus something that is not negative
    void AccessAt(u32 insn, const Access& a, u32 host, u32 offset) {
        const bool st = !a.vector && a.t != 31 && Spilled(a.t);
        const bool st2 = !a.vector && a.kind == Access::Pair && Spilled(a.t2);
        const u32 each = 1u << a.size;
        u32 access = a.plain & ~(31u << 5);
        if (a.kind == Access::Single && offset % each == 0 && offset / each < 4096) {
            access |= (offset / each) << 10 | host << 5;
        } else if (a.kind == Access::Single && offset < 256) {
            access = (insn & 0xC4C0001F) | 0x38000000 | offset << 12 | host << 5;
        } else if (a.kind == Access::Pair && offset % each == 0 && offset / each < 64) {
            access |= (offset / each) << 15 | host << 5;
        } else if (offset == 0) {
            access |= host << 5;
        } else {
            Emit(AddI(17, host, offset));
            access |= 17 << 5;
        }
        const auto name = [&](u32 bit, u32 r) { access = (access & ~(31u << bit)) | r << bit; };
        int borrowed = -1;
        if (a.load) {
            if (st) name(0, 16);
            if (st2) name(10, st ? 17 : 16);
        } else {
            if (st) {
                name(0, 16);
                Emit(LdrX(16, 31, Slot(a.t)));
            }
            if (st2) {
                u32 r = 16;
                if (st) {
                    borrowed = 0;
                    while (static_cast<u32>(borrowed) == host) borrowed++;
                    r = static_cast<u32>(borrowed);
                    Emit(StrX(r, 31, F_T2));
                }
                name(10, r);
                Emit(LdrX(r, 31, Slot(a.t2)));
            }
        }
        Emit(access);
        if (a.load) {
            if (st) Emit(StrX(16, 31, Slot(a.t)));
            if (st2) Emit(StrX(st ? 17 : 16, 31, Slot(a.t2)));
        }
        if (borrowed >= 0) Emit(LdrX(static_cast<u32>(borrowed), 31, F_T2));
    }
    // The instructions of a straight run, from the first one of a group to the last one of a group. 0: not worth it
    u32 Run(const std::vector<u32>& insns, u64 pc) {
        const u32 size = static_cast<u32>(insns.size());
        std::vector<Access> accesses(size);
        std::vector<Member> members(size);
        std::vector<Group> groups;
        struct Follow {
            int group = -1;
            s64 moved = 0;
        };
        std::array<Follow, 32> now{};
        for (u32 k = 0; k < size; k++) {
            const u32 i = insns[k];
            const bool memory = (Bits(i, 28, 25) & 0b0101) == 0b0100;
            if (memory) accesses[k] = Decode(i);
            const Access& a = accesses[k];
            bool moves = false;
            s64 by = 0;
            u32 base = 32;
            if (memory && CanJoin(a)) {
                Follow& f = now[a.n];
                const s64 from = f.moved + (a.mode == Access::Post ? 0 : a.offset), to = from + a.bytes;
                if (f.group >= 0) {
                    Group& g = groups[static_cast<u32>(f.group)];
                    if (std::max(g.high, to) - std::min(g.low, from) > 1024) f.group = -1;
                }
                if (f.group < 0) {
                    f = {static_cast<int>(groups.size()), 0};
                    const s64 start = a.mode == Access::Post ? 0 : a.offset;
                    groups.push_back({.n = a.n, .low = start, .high = start + a.bytes, .first = k, .last = k});
                }
                Group& g = groups[static_cast<u32>(f.group)];
                members[k] = {f.group, f.moved + (a.mode == Access::Post ? 0 : a.offset)};
                g.low = std::min(g.low, members[k].offset);
                g.high = std::max(g.high, members[k].offset + a.bytes);
                g.last = k;
                g.count++;
                g.stores |= !a.load || (a.kind == Access::Ordered && !a.load);
                if (a.mode == Access::Post || a.mode == Access::Pre) {
                    base = a.n;
                    if ((a.kind == Access::Structures || a.kind == Access::OneStructure) && a.m != 31) base = 32;
                    else {
                        moves = true;
                        by = a.kind == Access::Structures || a.kind == Access::OneStructure ? a.bytes : a.offset;
                    }
                }
            } else if ((i & 0xBF000000) == 0x91000000 && (i & 31) == Bits(i, 9, 5)) { // ADD, SUB Xn, Xn, #
                base = i & 31;
                moves = true;
                by = static_cast<s64>(Bits(i, 21, 10)) << (i >> 22 & 1 ? 12 : 0);
                if (i >> 30 & 1) by = -by;
            }
            u32 written = Written(i, a);
            if (moves) {
                written &= ~(1u << base);
                now[base].moved += by;
                if (memory && a.load && !a.vector && (a.t == base || (a.pair && a.t2 == base)) && base != 31) written |= 1u << base;
            }
            for (u32 r = 0; r < 32; r++) {
                if (written >> r & 1) now[r] = {};
            }
        }
        // Registers for them
        u32 first = size, last = 0;
        std::array<int, 3> until{-1, -1, -1}; // ours, and the two slots
        bool any = false;
        for (Group& g : groups) {
            if (g.count < 2) continue;
            u32 named = 0;
            for (u32 k = g.first; k <= g.last; k++) named |= Mentioned(insns[k]);
            if (until[0] < static_cast<int>(g.first)) {
                g.host = Near;
                until[0] = static_cast<int>(g.last);
            } else if (g.count >= 3) {
                for (int slot = 0; slot < 2 && g.host < 0; slot++) {
                    if (until[static_cast<u32>(slot) + 1] >= static_cast<int>(g.first)) continue;
                    for (const Group& other : groups) {
                        if (&other != &g && other.host >= 0 && other.last >= g.first && other.first <= g.last) named |= 1u << other.host;
                    }
                    for (int r = 25; r >= 0; r--) {
                        if (r >= 16 && r <= 18) continue;
                        if (named >> r & 1) continue;
                        g.host = r;
                        g.slot = slot;
                        until[static_cast<u32>(slot) + 1] = static_cast<int>(g.last);
                        break;
                    }
                }
            }
            if (g.host < 0) continue;
            any = true;
            first = std::min(first, g.first);
            last = std::max(last, g.last);
        }
        if (!any) return 0;
        if (first > 0) return first | 0x80000000; // (those before it are ordinary)

        ColdRun cold{pc, {insns.begin(), insns.begin() + last + 1}, {}, 0};
        std::array<std::int8_t, 2> waiting{-1, -1};
        for (u32 k = 0; k <= last; k++) {
            const Access& a = accesses[k];
            Group* const g = members[k].group >= 0 ? &groups[static_cast<u32>(members[k].group)] : nullptr;
            if (!g || g->host < 0) {
                u64 none = 0;
                Translate(insns[k], pc + k * 4, none);
                continue;
            }
            const u32 host = static_cast<u32>(g->host);
            if (g->first == k) {
                const auto miss = [&](u32 at, Range range) { cold.starts.push_back({at, range, k, waiting}); };
                u32 v = Base(g->n);
                if (g->low != 0) {
                    AddOffset(16, v, g->low);
                    v = 16;
                }
                Emit(AddI(17, v, static_cast<u32>(g->high - g->low - 1)));
                Emit(EorR(17, 17, v));
                miss(Emit(0x37000000 | 12 << 19 | 17), B14);
                Emit(Ubfx(17, v, 12, j.conf.page_bits));
                Emit(LdrIndexed(17, Tables, 17));
                miss(Emit(0xB4000000 | 17), B19);
                if (g->stores || j.conf.slow_loads) miss(Emit(0xB7000000 | (DirectTables::MarkedBit & 31) << 19 | 17), B14);
                if (g->slot >= 0) {
                    Emit(StrX(host, 31, F_BORROWED + static_cast<u32>(g->slot) * 8));
                    waiting[static_cast<u32>(g->slot)] = static_cast<std::int8_t>(host);
                }
                Emit(AddR(host, 17, v));
            }
            AccessAt(insns[k], a, host, static_cast<u32>(members[k].offset - g->low));
            if (a.kind != Access::Ordered) WriteBack(a);
            if (g->last == k && g->slot >= 0) {
                Emit(LdrX(host, 31, F_BORROWED + static_cast<u32>(g->slot) * 8));
                waiting[static_cast<u32>(g->slot)] = -1;
            }
        }
        cold.end = Here();
        cold_size += cold.code.size() * 80 + cold.starts.size() * 12;
        colds.push_back(std::move(cold));
        return last + 1;
    }
    void EmitCold() {
        for (std::size_t c = 0; c < colds.size(); c++) {
            const ColdRun run = std::move(colds[c]);
            std::vector<u32> where(run.code.size());
            u64 none = 0;
            for (u32 k = 0; k < run.code.size(); k++) {
                where[k] = Here();
                Translate(run.code[k], run.pc + k * 4, none);
            }
            BranchTo(run.end);
            for (const ColdStart& start : run.starts) {
                Patch(start.at, start.range, Here());
                for (u32 slot = 0; slot < 2; slot++) {
                    if (start.restore[slot] >= 0) Emit(LdrX(static_cast<u32>(start.restore[slot]), 31, F_BORROWED + slot * 8));
                }
                BranchTo(where[start.index]);
            }
        }
    }
    // Whether an instruction only goes on to the next one, and is one we know
    bool Plain(u32 i, u64 pc) {
        const u32 op = Bits(i, 28, 25);
        if (op == 0b1010 || op == 0b1011) return false;
        if ((op & 0b0101) == 0b0100) return Decode(i).kind != Access::None;
        if ((op & 0b0111) == 0b0111) return true;
        const std::size_t used = k.used;
        u64 none = 0;
        const bool ends = Translate(i, pc, none);
        k.used = used;
        return !ends;
    }

    // X17 = the code for the game's address in xn, else to the miss path
    void Lookup(u32 n, u64 pc, bool link) {
        const u32 r = Spilled(n) ? 0 : n;
        if (Spilled(n)) {
            Emit(StrX(0, 31, F_T2));
            Emit(LdrX(0, 31, Slot(n)));
        }
        Place(16, r, 17);
        Emit(LdpX(16, 17, 16, 0));
        Emit(EorR(16, 16, r));
        if (Spilled(n)) Emit(LdrX(0, 31, F_T2));
        misses.push_back({Emit(0xB5000000 | 16), n, pc, link}); // CBNZ
    }
    void Place(u32 d, u32 pc, u32 t) { // of its entry in the jump table of the core that runs this
        Emit(EorLsr(d, pc, pc, DirectTables::JumpBits));
        Emit(Ubfx(d, d, 2, DirectTables::JumpBits));
        Emit(LdrX(t, 31, F_JUMPS));
        Emit(AddShifted(d, t, d, 4));
    }

    // The instruction at pc. true: what follows is not reached from here
    bool Translate(u32 i, u64 pc, u64& furthest) {
        const auto unknown = [&] {
            Leave(pc, DirectStop::Unknown);
            return true;
        };
        const auto target = [&](u64 to) {
            if (to > pc) furthest = std::max(furthest, to);
            return to;
        };
        switch (Bits(i, 28, 25)) {
        case 0b1000:
        case 0b1001:
            switch (Bits(i, 25, 23)) {
            case 0:
            case 1: { // ADR, ADRP
                const s64 value = Signed(static_cast<u64>(Bits(i, 23, 5)) << 2 | Bits(i, 30, 29), 21);
                SetGuest(i & 31, i >> 31 ? (pc & ~0xFFFULL) + static_cast<u64>(value) * 4096 : pc + static_cast<u64>(value));
                return false;
            }
            case 2:
                CopyAny(i, {{0, static_cast<u8>(i >> 29 & 1 ? Dst : Dst | Sp)}, {5, Src | Sp}});
                return false;
            case 4:
                CopyAny(i, {{0, static_cast<u8>(Bits(i, 30, 29) == 3 ? Dst : Dst | Sp)}, {5, Src}});
                return false;
            case 5:
                CopyAny(i, {{0, static_cast<u8>(Bits(i, 30, 29) == 3 ? Both : Dst)}});
                return false;
            case 6:
                CopyAny(i, {{0, static_cast<u8>(Bits(i, 30, 29) == 1 ? Both : Dst)}, {5, Src}});
                return false;
            case 7:
                CopyAny(i, {{0, Dst}, {5, Src}, {16, Src}});
                return false;
            default:
                return unknown();
            }
        case 0b0101:
        case 0b1101:
            if (!(i >> 28 & 1)) {
                if ((i >> 24 & 1) && (i >> 21 & 1)) {
                    CopyAny(i, {{0, static_cast<u8>(i >> 29 & 1 ? Dst : Dst | Sp)}, {5, Src | Sp}, {16, Src}});
                } else {
                    CopyAny(i, {{0, Dst}, {5, Src}, {16, Src}});
                }
                return false;
            }
            switch (Bits(i, 24, 21)) {
            case 0b0000:
                if (Bits(i, 15, 10)) return unknown();
                CopyAny(i, {{0, Dst}, {5, Src}, {16, Src}});
                return false;
            case 0b0010:
                if (i >> 11 & 1) CopyAny(i, {{5, Src}});
                else CopyAny(i, {{5, Src}, {16, Src}});
                return false;
            case 0b0100:
                CopyAny(i, {{0, Dst}, {5, Src}, {16, Src}});
                return false;
            case 0b0110:
                if (i >> 30 & 1) {
                    if (Bits(i, 20, 16)) return unknown();
                    CopyAny(i, {{0, Dst}, {5, Src}});
                } else {
                    const u32 op = Bits(i, 15, 10); // divisions, shifts, checksums (newer ones may name the SP)
                    if (op != 2 && op != 3 && (op < 8 || op > 11) && (op < 16 || op > 23)) return unknown();
                    CopyAny(i, {{0, Dst}, {5, Src}, {16, Src}});
                }
                return false;
            default:
                if (!(i >> 24 & 1)) return unknown();
                CopyAny(i, {{0, Dst}, {5, Src}, {16, Src}, {10, Src}});
                return false;
            }
        case 0b0111:
        case 0b1111:
            if ((i & 0x7F20FC00) == 0x1E200000 || (i & 0x7F200000) == 0x1E000000) {
                const u32 op = Bits(i, 18, 16);
                if (op == 2 || op == 3 || op == 7) CopyAny(i, {{5, Src}});
                else CopyAny(i, {{0, Dst}});
            } else if ((i & 0x9FE08400) == 0x0E000400 && !(i >> 29 & 1)) {
                const u32 op = Bits(i, 14, 11);
                if (op == 1 || op == 3) CopyAny(i, {{5, Src}});
                else if (op == 5 || op == 7) CopyAny(i, {{0, Dst}});
                else Emit(i);
            } else {
                Emit(i);
            }
            return false;
        case 0b0100:
        case 0b0110:
        case 0b1100:
        case 0b1110:
            return Memory(i, pc) ? false : unknown();
        case 0b1010:
        case 0b1011:
            break;
        default:
            return unknown();
        }

        if ((i & 0x7C000000) == 0x14000000) {
            const u64 to = pc + static_cast<u64>(Signed(i & 0x3FFFFFF, 26) * 4);
            const bool link = i >> 31;
            if (link) {
                calls.push_back({Emit(0x94000000), pc, to});
                return false;
            }
            if (to <= pc) HaltCheck(pc);
            jumps.push_back({Emit(0x14000000), B26, target(to)});
            return true;
        }
        if ((i & 0xFF000010) == 0x54000000 || (i & 0x7E000000) == 0x34000000) {
            const u64 to = target(pc + static_cast<u64>(Signed(Bits(i, 23, 5), 19) * 4));
            if (to <= pc) HaltCheck(pc);
            u32 out = i & ~(0x7FFFFu << 5);
            if ((i & 0x7E000000) == 0x34000000 && Spilled(i & 31)) {
                Emit(LdrX(16, 31, Slot(i & 31)));
                out = (out & ~31u) | 16;
            }
            jumps.push_back({Emit(out), B19, to});
            return false;
        }
        if ((i & 0x7E000000) == 0x36000000) {
            const u64 to = target(pc + static_cast<u64>(Signed(Bits(i, 18, 5), 14) * 4));
            if (to <= pc) HaltCheck(pc);
            u32 out = i & ~(0x3FFFu << 5);
            if (Spilled(i & 31)) {
                Emit(LdrX(16, 31, Slot(i & 31)));
                out = (out & ~31u) | 16;
            }
            jumps.push_back({Emit(out), B14, to});
            return false;
        }
        if ((i & 0xFFE0001F) == 0xD4000001) {
            Leave(pc + 4, DirectStop::Svc, Bits(i, 20, 5));
            return false;
        }
        const u32 n = Bits(i, 9, 5);
        switch (i & 0xFFFFFC1F) {
        case 0xD61F0000:
            HaltCheck(pc);
            Lookup(n, pc, false);
            Emit(Br(17));
            return true;
        case 0xD63F0000:
            Lookup(n, pc, true);
            calls.push_back({Emit(0x94000000), pc, 0});
            return false;
        case 0xD65F0000:
            Lookup(n, pc, false);
            Emit(Ret(17));
            return true;
        }
        if ((i & 0xFFFFF01F) == 0xD503201F) return false; // hints
        if ((i & 0xFFFFF01F) == 0xD503301F) {
            const u32 op = Bits(i, 7, 5);
            if (op == 2) {
                Emit(MovN(17, 0));
                Emit(StrX(17, 31, F_EXCLUSIVE));
            } else if (op == 4) {
                Emit(0xD50330BF | (i & 0xF00)); // (DMB is enough for ordinary memory)
            } else if (op == 5) {
                Emit(i);
            } else if (op == 6) {
                HaltCheck(pc); // (changed code is taken up here)
                Emit(i);
            } else {
                return unknown();
            }
            return false;
        }
        if ((i & 0xFFD00000) == 0xD5100000) {
            const bool read = i >> 21 & 1;
            const u32 t = i & 31;
            switch (Bits(i, 19, 5) | 0x8000) {
            case 0xDA10: // NZCV
            case 0xDA20: // FPCR
            case 0xDA21: // FPSR
                CopyAny(i, {{0, static_cast<u8>(read ? Dst : Src)}});
                return false;
            case 0xDE82: // TPIDR_EL0
            case 0xDE83: { // TPIDRRO_EL0
                const u32 at = (i >> 5 & 1) ? F_TPIDRRO : F_TPIDR;
                if (read) {
                    if (t == 31) return false;
                    const u32 r = Spilled(t) ? 16 : t;
                    Emit(LdrX(r, 31, at));
                    if (r == 16) Emit(StrX(16, 31, Slot(t)));
                } else {
                    if (at == F_TPIDRRO) return unknown();
                    if (t != 31 && Spilled(t)) Emit(LdrX(16, 31, Slot(t)));
                    Emit(StrX(t != 31 && Spilled(t) ? 16 : t, 31, at));
                }
                return false;
            }
            case 0xDF00: // CNTFRQ
            case 0xDF01: // CNTPCT
            case 0xDF02: // CNTVCT
            case 0xD801: // CTR
            case 0xD807: // DCZID
                if (!read) return unknown();
                AlwaysSlow(i, pc);
                return false;
            }
            return unknown();
        }
        switch (i & 0xFFFFFFE0) {
        case 0xD50B7A20: // DC CVAC
        case 0xD50B7B20: // DC CVAU
        case 0xD50B7E20: // DC CIVAC
            return false;
        case 0xD50B7520: // IC IVAU
            AlwaysSlow(i, pc);
            return false;
        case 0xD50B7420: { // DC ZVA
            SlowPath slow{i, pc, 0, {}, {}, 0};
            const u32 t = i & 31;
            if (t == 31) return unknown();
            const u32 v = Base(t);
            Emit(0x927AE400 | v << 5 | 16); // AND X16, v, #~63
            Translate(16, true, 1, slow);
            Emit(AddR(17, 17, 16));
            for (u32 k = 0; k < 4; k++) Emit(StpX(31, 31, 17, k * 16));
            slow.resume = Here();
            slows.push_back(slow);
            return false;
        }
        }
        return unknown();
    }
};

// ---- The parts every stretch uses ----
extern "C" {
static std::uint64_t HinokiDirectSlow(DirectJit* jit, const std::uint32_t* data) { return jit->Slow(data); }
static void HinokiDirectLight(DirectJit* jit, std::uint64_t address, std::uint32_t access, std::uint64_t* frame) {
    jit->Light(address, access, frame);
}
static std::uint64_t HinokiDirectResolve(DirectJit* jit, std::uint64_t pc, std::uint64_t site) {
    return reinterpret_cast<std::uint64_t>(jit->Resolve(pc, site));
}
}

void DirectJit::Prepare() {
    Unit c{*this};
    const u32 X = At(&DirectState::x), V = At(&DirectState::v), S = At(&DirectState::sp);
    const auto save = [&] { // everything but x16, x17, which go to T0 and T1
        c.Emit(StpX(16, 17, 31, F_T0));
        c.Emit(LdrX(16, 31, F_STATE));
        for (u32 r = 0; r < 16; r += 2) c.Emit(StpX(r, r + 1, 16, X + r * 8));
        for (u32 r = 19; r < 25; r += 2) c.Emit(StpX(r, r + 1, 16, X + r * 8));
        c.Emit(StrX(25, 16, X + 25 * 8));
        c.Emit(StpX(29, 30, 16, X + 29 * 8));
        c.Emit(LdpX(0, 1, 31, Slot(16)));
        c.Emit(StpX(0, 1, 16, X + 16 * 8));
        c.Emit(LdrX(0, 31, Slot(18)));
        c.Emit(StrX(0, 16, X + 18 * 8));
        c.Emit(LdrX(0, 31, Slot(26)));
        c.Emit(StrX(0, 16, X + 26 * 8));
        c.Emit(LdpX(0, 1, 31, Slot(27)));
        c.Emit(StpX(0, 1, 16, X + 27 * 8));
        c.Emit(StrX(Near, 31, F_NEAR));
        c.Emit(StrX(GuestSp, 16, S));
        c.Emit(0xD53B4200); // MRS X0, NZCV
        c.Emit(StrW(0, 16, At(&DirectState::nzcv)));
        c.Emit(0xD53B4400); // FPCR
        c.Emit(StrW(0, 16, At(&DirectState::fpcr)));
        c.Emit(0xD53B4420); // FPSR
        c.Emit(StrW(0, 16, At(&DirectState::fpsr)));
        c.Emit(LdrX(0, 31, F_TPIDR));
        c.Emit(StrX(0, 16, At(&DirectState::tpidr)));
        c.Emit(LdrX(0, 31, F_EXCLUSIVE));
        c.Emit(StrX(0, 16, At(&DirectState::exclusive_address)));
        c.Emit(LdpX(0, 1, 31, F_VALUE));
        c.Emit(StpX(0, 1, 16, At(&DirectState::exclusive_value)));
        c.Emit(AddI(17, 16, V));
        for (u32 r = 0; r < 32; r += 2) c.Emit(StpQ(r, r + 1, 17, r * 16));
        c.Emit(LdrX(0, 31, F_FPCR)); // C++'s own way to round
        c.Emit(0xD51B4400);
    };
    const auto load = [&] { // X16: the state
        c.Emit(AddI(17, 16, V));
        for (u32 r = 0; r < 32; r += 2) c.Emit(LdpQ(r, r + 1, 17, r * 16));
        c.Emit(LdpX(0, 1, 16, X + 16 * 8));
        c.Emit(StpX(0, 1, 31, Slot(16)));
        c.Emit(LdrX(0, 16, X + 18 * 8));
        c.Emit(StrX(0, 31, Slot(18)));
        c.Emit(LdrX(0, 16, X + 26 * 8));
        c.Emit(StrX(0, 31, Slot(26)));
        c.Emit(LdpX(0, 1, 16, X + 27 * 8));
        c.Emit(StpX(0, 1, 31, Slot(27)));
        c.Emit(LdrX(Near, 31, F_NEAR));
        c.Emit(LdrW(0, 16, At(&DirectState::nzcv)));
        c.Emit(0xD51B4200);
        c.Emit(LdrW(0, 16, At(&DirectState::fpcr)));
        c.Emit(0xD51B4400);
        c.Emit(LdrW(0, 16, At(&DirectState::fpsr)));
        c.Emit(0xD51B4420);
        c.Emit(LdrX(0, 16, At(&DirectState::tpidr)));
        c.Emit(StrX(0, 31, F_TPIDR));
        c.Emit(LdrX(0, 16, At(&DirectState::tpidrro)));
        c.Emit(StrX(0, 31, F_TPIDRRO));
        c.Emit(LdrX(0, 16, At(&DirectState::exclusive_address)));
        c.Emit(StrX(0, 31, F_EXCLUSIVE));
        c.Emit(LdpX(0, 1, 16, At(&DirectState::exclusive_value)));
        c.Emit(StpX(0, 1, 31, F_VALUE));
        c.Emit(LdrX(GuestSp, 16, S));
        for (u32 r = 0; r < 16; r += 2) c.Emit(LdpX(r, r + 1, 16, X + r * 8));
        for (u32 r = 19; r < 25; r += 2) c.Emit(LdpX(r, r + 1, 16, X + r * 8));
        c.Emit(LdrX(25, 16, X + 25 * 8));
        c.Emit(LdpX(29, 30, 16, X + 29 * 8));
    };

    // enter(state, jit, code, page table, jump table)
    code.enter = c.Here();
    c.Emit(SubI(31, 31, SavedSize + F_SIZE));
    for (u32 k = 0; k < 6; k++) c.Emit(StpX(19 + k * 2, 20 + k * 2, 31, F_SIZE + k * 16));
    for (u32 k = 0; k < 4; k++) c.Emit(StpD(8 + k * 2, 9 + k * 2, 31, F_SIZE + 96 + k * 16));
    c.Emit(0xD53B4400 | 9);
    c.Emit(StrX(9, 31, F_FPCR));
    c.Emit(StrX(0, 31, F_STATE));
    c.Emit(StrX(1, 31, F_JIT));
    c.Emit(StrX(2, 31, F_T0));
    c.AddOffset(9, 0, At(&DirectState::halt));
    c.Emit(StrX(9, 31, F_HALT));
    c.Emit(StrX(4, 31, F_JUMPS));
    c.Emit(MovR(Tables, 3));
    c.Emit(MovR(16, 0));
    load();
    c.Emit(LdrX(17, 31, F_T0));
    c.Emit(Br(17));

    // X16: pc, X17: why
    code.leave = c.Here();
    save();
    c.Emit(LdpX(0, 1, 31, F_T0));
    c.Emit(StrX(0, 16, At(&DirectState::pc)));
    c.Emit(StrX(1, 16, At(&DirectState::stop)));
    const u32 out = c.Here();
    for (u32 k = 0; k < 6; k++) c.Emit(LdpX(19 + k * 2, 20 + k * 2, 31, F_SIZE + k * 16));
    for (u32 k = 0; k < 4; k++) c.Emit(LdpD(8 + k * 2, 9 + k * 2, 31, F_SIZE + 96 + k * 16));
    c.Emit(AddI(31, 31, SavedSize + F_SIZE));
    c.Emit(0xD65F03C0);

    const auto call = [&](u64 function) { // (jit, T0 or T1...) -> where to go on, 0: leave
        c.Constant(9, function);
        c.Emit(Blr(9));
        c.Patch(c.Emit(0xB4000000), Unit::B19, out);
        c.Emit(StrX(0, 31, F_T0));
        c.Emit(LdrX(16, 31, F_STATE));
        load();
        c.Emit(LdrX(17, 31, F_T0));
        c.Emit(Br(17));
    };
    // X17: the four words of a slow path
    code.slow_call = c.Here();
    save();
    c.Emit(LdrX(0, 31, F_JIT));
    c.Emit(LdrX(1, 31, F_T1));
    call(reinterpret_cast<u64>(&HinokiDirectSlow));
    // X16: pc. Two addresses can share an entry: the one that was there before is in the entry beside it
    code.miss_call = c.Here();
    c.Emit(StrX(0, 31, F_T0));
    c.Place(17, 16, 0);
    c.Emit(0xD27C0000 | 17 << 5 | 17); // EOR X17, X17, #16
    c.Emit(LdpX(0, 17, 17, 0));
    c.Emit(EorR(0, 0, 16));
    const u32 unknown = c.Emit(0xB5000000); // CBNZ X0
    c.Emit(LdrX(0, 31, F_T0));
    c.Emit(Br(17));
    c.Patch(unknown, Unit::B19, c.Here());
    c.Emit(LdrX(0, 31, F_T0));
    c.Emit(MovZ(17, 0, 0));
    // X16: pc, X17: the jump that led here
    code.link_call = c.Here();
    save();
    c.Emit(LdrX(0, 31, F_JIT));
    c.Emit(LdpX(1, 2, 31, F_T0));
    call(reinterpret_cast<u64>(&HinokiDirectResolve));

    // X16: the address, X30: 8 bytes before what to do. The game's x30 is in the frame
    code.light_call = c.Here();
    c.Emit(StpX(16, 30, 31, F_T0));
    c.Emit(LdrX(16, 31, F_STATE));
    for (u32 r = 0; r < 16; r += 2) c.Emit(StpX(r, r + 1, 16, X + r * 8));
    for (u32 r = 19; r < 25; r += 2) c.Emit(StpX(r, r + 1, 16, X + r * 8));
    c.Emit(StrX(25, 16, X + 25 * 8));
    c.Emit(StrX(29, 16, X + 29 * 8));
    c.Emit(AddI(17, 16, V));
    for (u32 r = 0; r < 32; r += 2) c.Emit(StpQ(r, r + 1, 17, r * 16));
    c.Emit(0xD53B4200 | 5); // MRS X5, NZCV
    c.Emit(0xD53B4400 | 6); // MRS X6, FPCR (setting it is slow, and it is almost always the same as C++'s)
    c.Emit(StpX(6, 5, 31, F_GUEST_FPCR));
    c.Emit(LdrX(7, 31, F_FPCR));
    c.Emit(EorR(6, 6, 7));
    const u32 same = c.Emit(0xB4000000 | 6);
    c.Emit(0xD51B4400 | 7);
    c.Patch(same, Unit::B19, c.Here());
    c.Emit(LdrX(0, 31, F_JIT));
    c.Emit(LdrX(1, 31, F_T0));
    c.Emit(0xB9400000 | 2 << 10 | 30 << 5 | 2); // LDR W2, [X30, #8]
    c.Emit(AddI(3, 31, 0));
    c.Constant(9, reinterpret_cast<u64>(&HinokiDirectLight));
    c.Emit(Blr(9));
    c.Emit(LdpX(6, 5, 31, F_GUEST_FPCR));
    c.Emit(0xD51B4200 | 5);
    c.Emit(LdrX(7, 31, F_FPCR));
    c.Emit(EorR(7, 6, 7));
    const u32 same2 = c.Emit(0xB4000000 | 7);
    c.Emit(0xD51B4400 | 6);
    c.Patch(same2, Unit::B19, c.Here());
    c.Emit(LdrX(16, 31, F_STATE));
    c.Emit(AddI(17, 16, V));
    for (u32 r = 0; r < 32; r += 2) c.Emit(LdpQ(r, r + 1, 17, r * 16));
    for (u32 r = 0; r < 16; r += 2) c.Emit(LdpX(r, r + 1, 16, X + r * 8));
    for (u32 r = 19; r < 25; r += 2) c.Emit(LdpX(r, r + 1, 16, X + r * 8));
    c.Emit(LdrX(25, 16, X + 25 * 8));
    c.Emit(LdrX(29, 16, X + 29 * 8));
    c.Emit(LdrX(30, 31, F_T1));
    c.Emit(Ret(30));

    Flush(0, code.used);
    code.fixed = code.used;
}

void DirectJit::Flush(std::size_t from, std::size_t to) {
    u8* const start = const_cast<u8*>(code.execute) + from;
#ifdef __APPLE__
    sys_icache_invalidate(start, to - from);
#else
    __builtin___clear_cache(reinterpret_cast<char*>(start), reinterpret_cast<char*>(start) + (to - from));
#endif
}

DirectJit::DirectJit(const Config& config) : conf{config}, code{*config.code} {
    jumps = conf.pages - (std::size_t{conf.core} + 1) * DirectTables::Jumps * 2;
    const std::lock_guard lock{code.lock};
    if (code.fixed == 0) {
        conf.callbacks->Writing(true);
        Prepare();
        conf.callbacks->Writing(false);
        statistics = {};
    }
    CatchUp();
    const std::lock_guard changes{code.changes_lock};
    code.cores.push_back(this);
}

DirectJit::~DirectJit() {
    const std::lock_guard lock{code.lock};
    const std::lock_guard changes{code.changes_lock};
    std::erase(code.cores, this);
}

// The code that this core knew is not to be used any more
void DirectJit::CatchUp() {
    seen = code.generation.load(std::memory_order_relaxed);
    std::fill_n(jumps, DirectTables::Jumps * 2, NoPc);
}

void DirectJit::WaitForTurn(Lock& lock) {
    while (code.dropping.load(std::memory_order_relaxed)) {
        lock.unlock();
        std::this_thread::yield();
        lock.lock();
    }
}

// The memory is full. This core is not inside; the others have to leave before it is used again
void DirectJit::StartOver(Lock& lock) {
    code.dropping.store(true, std::memory_order_seq_cst);
    for (;;) {
        bool somebody = false;
        for (DirectJit* const core : code.cores) {
            if (core == this || !core->inside.load(std::memory_order_seq_cst)) continue;
            core->state.halt.fetch_or(2);
            somebody = true;
        }
        if (!somebody) break;
        lock.unlock();
        std::this_thread::yield();
        lock.lock();
    }
    code.used = code.fixed;
    code.pages.clear();
    code.generation.fetch_add(1, std::memory_order_seq_cst);
    code.dropping.store(false, std::memory_order_seq_cst);
    ++statistics.clears;
    CatchUp();
}

const u8* DirectJit::Find(u64 pc) const {
    const auto page = code.pages.find(pc >> 12);
    if (page == code.pages.end()) return nullptr;
    const u32 offset = page->second[pc >> 2 & 1023];
    return offset ? code.execute + offset : nullptr;
}

const u8* DirectJit::Compile(u64 pc, Lock& lock) {
    if (code.size - code.used < 256 * 1024) StartOver(lock);
    ++statistics.compiled;
    const auto since = std::chrono::steady_clock::now();
    const std::size_t start = code.used;
    for (std::size_t limit = 24 * 1024;; limit /= 2) {
        std::vector<std::uint32_t*> made;
        bool too_long = false;
        const u8* const at = Piece(pc, limit, made, too_long);
        if (!too_long) {
            statistics.ns += static_cast<u64>(std::chrono::nanoseconds(std::chrono::steady_clock::now() - since).count());
            return at;
        }
        for (std::uint32_t* const place : made) *place = 0;
        code.used = start;
        ++statistics.again;
        if (limit < 256) std::abort(); // (one instruction and what belongs to it always fit)
    }
}

const u8* DirectJit::Piece(u64 pc, std::size_t limit, std::vector<std::uint32_t*>& made, bool& too_long) {
    const u32 begin = static_cast<u32>(code.used);
    Unit c{*this};
    u64 furthest = pc, at = pc;
    std::uint32_t* page = nullptr;
    u64 page_number = ~0ULL, next_run = 0;
    for (;; at += 4) {
        if (const u8* const known = at == pc ? nullptr : Find(at)) {
            c.BranchTo(static_cast<u32>(known - code.execute));
            break;
        }
        // (TBZ reaches 32 KiB, and what follows the code has to be within that)
        if (code.used - begin + c.cold_size + c.slows.size() * 24 + c.lights.size() * 36 + c.stops.size() * 24 + (c.jumps.size() + c.calls.size() * 2 + c.misses.size()) * 24 > limit && at != pc) {
            c.jumps.push_back({c.Emit(0x14000000), Unit::B26, at});
            break;
        }
        const std::optional<u32> insn = (at & 3) ? std::nullopt : conf.callbacks->ReadCode(at);
        if (!insn) {
            if (at == pc) return nullptr;
            c.Leave(at, DirectStop::NoCode);
            break;
        }
        if (at >> 12 != page_number) {
            page_number = at >> 12;
            DirectCode::Page& owner = code.pages[page_number];
            if (!owner) owner = std::make_unique<std::uint32_t[]>(1024);
            page = owner.get();
        }
        page[at >> 2 & 1023] = static_cast<u32>(code.used);
        made.push_back(&page[at >> 2 & 1023]);
        ++statistics.instructions;
        // Several accesses near each other? Only as far as nothing is known to jump to
        if (at >= next_run && (Bits(*insn, 28, 25) & 0b0101) == 0b0100) {
            std::vector<u32> run;
            for (u64 next = at; run.size() < std::min<std::size_t>(48, limit / 128); next += 4) {
                if (next != at && (Find(next) || std::any_of(c.jumps.begin(), c.jumps.end(), [&](const auto& jump) { return jump.target == next; }))) break;
                const std::optional<u32> i = next == at ? insn : conf.callbacks->ReadCode(next);
                if (!i || !c.Plain(*i, next)) break;
                run.push_back(*i);
            }
            const u32 done = run.size() < 2 ? 0 : c.Run(run, at);
            if (done >> 31) {
                next_run = at + (done & 0xFFFF) * 4;
            } else if (done) {
                at += (done - 1) * 4;
                statistics.instructions += done - 1;
                continue;
            } else {
                next_run = at + run.size() * 4;
            }
        }
        if (c.Translate(*insn, at, furthest) && furthest <= at) break;
    }
    c.EmitCold();

    // Loads and stores that need C++
    c.EmitLights();
    for (const Unit::SlowPath& slow : c.slows) {
        for (u32 k = 0; k < slow.count; k++) c.Patch(slow.at[k], slow.range[k], c.Here());
        c.Emit(0x10000000 | 2 << 5 | 17); // ADR X17, the data
        c.BranchTo(code.slow_call);
        c.Emit(slow.insn);
        c.Emit(static_cast<u32>(slow.pc));
        c.Emit(static_cast<u32>(slow.pc >> 32));
        c.Emit(slow.resume);
    }
    for (const Unit::Stop& stop : c.stops) {
        c.Patch(stop.at, Unit::B19, c.Here());
        c.Leave(stop.pc, DirectStop::Halted);
    }
    for (const Unit::Miss& miss : c.misses) {
        c.Patch(miss.at, Unit::B19, c.Here());
        if (miss.n == 31) c.Emit(MovZ(16, 0, 0));
        else c.Emit(Spilled(miss.n) ? LdrX(16, 31, Slot(miss.n)) : MovR(16, miss.n));
        if (miss.link) c.Constant(30, miss.pc + 4);
        c.BranchTo(code.miss_call);
    }
    for (const Unit::Call& call : c.calls) {
        c.Patch(call.at, Unit::B26, c.Here());
        c.Constant(30, call.pc + 4);
        if (call.target) c.jumps.push_back({c.Emit(0x14000000), Unit::B26, call.target});
        else c.Emit(Br(17));
    }
    // Jumps to code that is there, and to code that is made when it is needed
    std::vector<std::pair<u64, u32>> stubs;
    for (const Unit::Jump& jump : c.jumps) {
        if (const u8* const known = Find(jump.target)) {
            const u32 to = static_cast<u32>(known - code.execute);
            if (Unit::Reaches(jump.at, jump.range, to)) {
                c.Patch(jump.at, jump.range, to);
                continue;
            }
        }
        auto stub = std::find_if(stubs.begin(), stubs.end(), [&](const auto& s) { return s.first == jump.target; });
        if (stub == stubs.end()) {
            stubs.emplace_back(jump.target, c.Here());
            stub = stubs.end() - 1;
            if (const u8* const known = Find(jump.target)) {
                c.BranchTo(static_cast<u32>(known - code.execute));
            } else {
                // Later the first of them jumps there. (Another core may run it at that moment: a jump may become
                // another jump then, but nothing else may)
                c.Emit(0x14000001);
                c.Emit(0x10000000 | 0x7FFFF << 5 | 17); // ADR X17, the instruction before
                c.Constant(16, jump.target);
                c.BranchTo(code.link_call);
            }
        }
        c.Patch(jump.at, jump.range, stub->second);
    }
    if (c.too_long) {
        too_long = true;
        return nullptr;
    }
    statistics.bytes += code.used - begin;
    Flush(begin, code.used);
    return code.execute + begin;
}

// Into the jump table, and what was there goes to the place beside it
void DirectJit::Remember(u64 pc, const u8* at) {
    u64* const entry = jumps + JumpIndex(pc) * 2;
    if (entry[0] != NoPc && entry[0] != pc) {
        u64* const beside = jumps + (JumpIndex(pc) ^ 1) * 2;
        beside[0] = entry[0];
        beside[1] = entry[1];
    }
    entry[0] = pc;
    entry[1] = reinterpret_cast<u64>(at);
}

// Code that another core has just made: nothing old may be left in this one's pipeline
static void Synchronize() {
#ifdef __aarch64__
    __asm__ volatile("isb" ::: "memory");
#endif
}

const u8* DirectJit::Resolve(u64 pc, u64 site) {
    struct Write {
        DirectCallbacks& c;
        explicit Write(DirectCallbacks& callbacks) : c{callbacks} { c.Writing(true); }
        ~Write() { c.Writing(false); }
    } writing{*conf.callbacks};
    inside.store(false, std::memory_order_seq_cst);
    Lock lock{code.lock};
    WaitForTurn(lock);
    ApplyChanges();
    const u64 before = seen;
    if (seen != code.generation) CatchUp();
    const u8* at = Find(pc);
    if (!at) at = Compile(pc, lock);
    if (!at) {
        state.pc = pc;
        state.stop = static_cast<u64>(DirectStop::NoCode);
        return nullptr;
    }
    if (site) {
        if (before == seen) { // (else the jump is in code that is not used any more)
            const u32 from = static_cast<u32>(reinterpret_cast<const u8*>(site) - code.execute);
            const u32 to = static_cast<u32>(at - code.execute);
            const u32 insn = 0x14000000 | ((to - from) / 4 & 0x3FFFFFF);
            __atomic_store_n(reinterpret_cast<u32*>(code.write + from), insn, __ATOMIC_RELEASE);
            Flush(from, from + 4);
        }
    } else {
        ++statistics.misses;
        Remember(pc, at);
    }
    inside.store(true, std::memory_order_seq_cst);
    lock.unlock();
    Synchronize();
    return at;
}

void DirectCode::Invalidate(u64 address, std::size_t length) {
    if (!length) return;
    const u64 last = length - 1 > ~address ? ~0ULL : address + length - 1;
    const std::pair<u64, u64> range{address >> 12, last >> 12};
    const std::lock_guard guard{changes_lock};
    if (changes.empty() || changes.back() != range) changes.push_back(range); // (asked for once for each core)
    changed.store(true, std::memory_order_seq_cst);
    for (DirectJit* const core : cores) core->state.halt.fetch_or(2);
}

// All code so far is given up if some of it was made from memory that changed. It stays where it is: other cores
// may be running it, until they notice
void DirectJit::ApplyChanges() {
    if (!code.changed.load(std::memory_order_acquire)) return;
    std::vector<std::pair<u64, u64>> ranges;
    {
        const std::lock_guard guard{code.changes_lock};
        ranges.swap(code.changes);
        code.changed.store(false, std::memory_order_relaxed);
    }
    const auto& pages = code.pages;
    for (const auto& [first, last] : ranges) {
        bool touched = false;
        if (last - first >= pages.size()) {
            for (const auto& page : pages) touched |= page.first >= first && page.first <= last;
        } else {
            for (u64 number = first; number <= last; number++) touched |= pages.contains(number);
        }
        if (!touched) continue;
        code.pages.clear();
        code.generation.fetch_add(1, std::memory_order_seq_cst);
        ++statistics.changes;
        return;
    }
}

// Where to go on. From here on the core counts as running code
const u8* DirectJit::Enter(u64 pc) {
    inside.store(true, std::memory_order_seq_cst);
    if (!code.dropping.load(std::memory_order_seq_cst) && !code.changed.load(std::memory_order_acquire) &&
        seen == code.generation.load(std::memory_order_seq_cst)) {
        for (const u64 index : {JumpIndex(pc), JumpIndex(pc) ^ 1}) {
            const u64* const entry = jumps + index * 2;
            if (entry[0] == pc) return reinterpret_cast<const u8*>(entry[1]);
        }
    }
    inside.store(false, std::memory_order_seq_cst);
    Lock lock{code.lock};
    WaitForTurn(lock);
    ApplyChanges();
    if (seen != code.generation) CatchUp();
    const u8* at = Find(pc);
    if (!at) {
        conf.callbacks->Writing(true);
        at = Compile(pc, lock);
        conf.callbacks->Writing(false);
    }
    if (!at) return nullptr;
    Remember(pc, at);
    inside.store(true, std::memory_order_seq_cst);
    lock.unlock();
    Synchronize();
    return at;
}

DirectStop DirectJit::Run() {
    using Go = void (*)(DirectState*, DirectJit*, const u8*, u64*, u64*);
    const auto go = reinterpret_cast<Go>(const_cast<u8*>(code.execute) + code.enter);
    for (;;) {
        if (state.halt.exchange(0) & ~2u) return DirectStop::Halted;
        const u8* const at = Enter(state.pc);
        if (!at) return DirectStop::NoCode;
        go(&state, this, at, conf.pages, jumps);
        inside.store(false, std::memory_order_seq_cst);
        const auto why = static_cast<DirectStop>(state.stop & 0xFF);
        svc_number = static_cast<u32>(state.stop >> 8);
        if (why == DirectStop::Halted) continue; // (which of the two it was)
        if (why == DirectStop::Unknown) ++statistics.unknown;
        return why;
    }
}

// ---- An ordinary load or store in C++ ----
void DirectJit::Light(u64 address, u32 access, u64* frame) {
    ++statistics.slow;
    const u32 size = access >> 10 & 7, sign = access >> 13 & 3;
    const bool load = access >> 15 & 1, vector = access >> 16 & 1, pair = access >> 17 & 1;
    const std::size_t each = std::size_t{1} << size, bytes = each << pair;
    alignas(16) u8 buffer[32];
    const auto place = [&](u32 r) -> u64& {
        if (r == 30) return frame[F_LR / 8];
        return Spilled(r) ? frame[Slot(r) / 8] : state.x[r];
    };
    const bool whole = (address & 4095) + bytes <= 4096;
    statistics.marked += whole;
    const auto go = [&](auto&& each_piece) {
        if (whole && bytes <= 16) return each_piece(address, std::size_t{0}, bytes);
        for (std::size_t done = 0; done < bytes;) {
            const std::size_t part = std::min({bytes - done, static_cast<std::size_t>(4096 - ((address + done) & 4095)), std::size_t{16}});
            each_piece(address + done, done, part);
            done += part;
        }
    };
    if (load) {
        go([&](u64 a, std::size_t done, std::size_t part) { conf.callbacks->Read(a, buffer + done, part); });
        for (u32 k = 0; k <= u32{pair}; k++) {
            const u32 r = access >> (k * 5) & 31;
            const u8* const from = buffer + k * each;
            if (vector) {
                state.v[r][0] = state.v[r][1] = 0;
                std::memcpy(state.v[r], from, each);
            } else if (r != 31) {
                u64 value = 0;
                std::memcpy(&value, from, each);
                if (sign) value = static_cast<u64>(Signed(value, static_cast<u32>(each * 8)));
                if (sign == 2) value = static_cast<u32>(value);
                place(r) = value;
            }
        }
    } else {
        for (u32 k = 0; k <= u32{pair}; k++) {
            const u32 r = access >> (k * 5) & 31;
            const u64 value = vector || r == 31 ? 0 : place(r);
            std::memcpy(buffer + k * each, vector ? static_cast<const void*>(state.v[r]) : &value, each);
        }
        go([&](u64 a, std::size_t done, std::size_t part) { conf.callbacks->Write(a, buffer + done, part); });
    }
}

// ---- One instruction in C++: pages the GPU also uses, accesses across pages, and rare ones ----
u64 DirectJit::Slow(const u32* data) {
    ++statistics.slow;
    const u32 i = data[0];
    const u64 pc = data[1] | u64{data[2]} << 32;
    const u64 resume = reinterpret_cast<u64>(code.execute + data[3]);
    DirectState& s = state;
    s.pc = pc;
    const auto get = [&](u32 r) { return r == 31 ? 0 : s.x[r]; };
    const auto set = [&](u32 r, u64 value) {
        if (r != 31) s.x[r] = value;
    };
    const auto base = [&](u32 r) -> u64& { return r == 31 ? s.sp : s.x[r]; };
    const auto pieces = [](u64 address, std::size_t size, auto&& each) {
        for (std::size_t done = 0; done < size;) {
            const std::size_t part = std::min({size - done, static_cast<std::size_t>(4096 - ((address + done) & 4095)), std::size_t{16}});
            each(address + done, done, part);
            done += part;
        }
    };
    const auto read = [&](u64 address, void* to, std::size_t size) {
        pieces(address, size, [&](u64 a, std::size_t done, std::size_t part) { conf.callbacks->Read(a, static_cast<u8*>(to) + done, part); });
    };
    const auto write = [&](u64 address, const void* from, std::size_t size) {
        pieces(address, size, [&](u64 a, std::size_t done, std::size_t part) { conf.callbacks->Write(a, static_cast<const u8*>(from) + done, part); });
    };

    if ((i & 0xFFF00000) == 0xD5300000) {
        u64 value = 0;
        switch (Bits(i, 19, 5) | 0x8000) {
        case 0xDF00: value = 19200000; break;
        case 0xDF01:
        case 0xDF02:
            value = conf.callbacks->Ticks();
            ++statistics.clock;
            break;
        case 0xD801: value = 0x8444c004; break;
        case 0xD807: value = 4; break;
        }
        set(i & 31, value);
        return resume;
    }
    if ((i & 0xFFFFFFE0) == 0xD50B7520) {
        conf.callbacks->InvalidateCode(get(i & 31) & ~63ULL, 64);
        return resume;
    }
    if ((i & 0xFFFFFFE0) == 0xD50B7420) {
        const u8 zeros[64]{};
        write(get(i & 31) & ~63ULL, zeros, 64);
        return resume;
    }

    const Access a = Decode(i);
    alignas(16) u8 buffer[64]{};
    if (a.kind == Access::LoadExclusive) {
        const u64 address = base(a.n);
        read(address, buffer, a.bytes);
        s.exclusive_address = address;
        std::memcpy(s.exclusive_value, buffer, 16);
        std::atomic_thread_fence(std::memory_order_acquire);
        u64 value[2]{};
        const std::size_t each = std::size_t{1} << a.size;
        std::memcpy(&value[0], buffer, each);
        set(a.t, value[0]);
        if (a.pair) {
            std::memcpy(&value[1], buffer + each, each);
            set(a.t2, value[1]);
        }
        return resume;
    }
    if (a.kind == Access::StoreExclusive) {
        const u64 address = base(a.n);
        const std::size_t each = std::size_t{1} << a.size;
        const u64 value[2]{get(a.t), get(a.t2)};
        std::memcpy(buffer, &value[0], each);
        if (a.pair) std::memcpy(buffer + each, &value[1], each);
        const bool done = address == s.exclusive_address && conf.callbacks->Swap(address, s.exclusive_value, buffer, a.bytes);
        s.exclusive_address = ~0ULL;
        set(a.s, done ? 0 : 1);
        return resume;
    }

    u64 address = a.kind == Access::Literal ? pc + static_cast<u64>(a.offset) : base(a.n);
    if (a.mode == Access::Register) {
        u64 offset = get(a.m);
        if (a.option == 2) offset = static_cast<u32>(offset);
        if (a.option == 6) offset = static_cast<u64>(Signed(offset & 0xFFFFFFFF, 32));
        address += offset << a.shift;
    } else if (a.mode != Access::Post && a.kind != Access::Literal) {
        address += static_cast<u64>(a.offset);
    }
    const std::size_t each = std::size_t{1} << a.size;
    statistics.marked += (address & 4095) + a.bytes <= 4096;

    if (a.kind == Access::Structures || a.kind == Access::OneStructure) {
        const u32 q = i >> 30 & 1;
        if (a.load) read(address, buffer, a.bytes);
        std::size_t place = 0;
        const auto element = [&](u32 r, u32 index) {
            u8* const reg = reinterpret_cast<u8*>(s.v[r & 31]) + index * each;
            if (a.load) std::memcpy(reg, buffer + place, each);
            else std::memcpy(buffer + place, reg, each);
            place += each;
        };
        if (a.kind == Access::Structures) {
            const u32 op = Bits(i, 15, 12);
            const u32 together = op == 0 ? 4 : op == 4 ? 3 : op == 8 ? 2 : 1;
            const u32 registers = a.bytes / (q ? 16 : 8), repeat = registers / together;
            if (a.load) {
                for (u32 r = 0; r < registers; r++) s.v[(a.t + r) & 31][0] = s.v[(a.t + r) & 31][1] = 0;
            }
            for (u32 r = 0; r < repeat; r++) {
                for (u32 e = 0; e < (q ? 16u : 8u) / each; e++) {
                    for (u32 k = 0; k < together; k++) element(a.t + r + k, e);
                }
            }
        } else {
            const u32 elements = ((i >> 13 & 1) << 1 | (i >> 21 & 1)) + 1, scale = Bits(i, 15, 14);
            if (scale == 3) {
                for (u32 k = 0; k < elements; k++) {
                    u8* const reg = reinterpret_cast<u8*>(s.v[(a.t + k) & 31]);
                    std::memset(reg, 0, 16);
                    for (std::size_t e = 0; e < (q ? 16u : 8u); e += each) std::memcpy(reg + e, buffer + k * each, each);
                }
            } else {
                const u32 index = (q << 3 | Bits(i, 12, 10)) >> a.size;
                for (u32 k = 0; k < elements; k++) element(a.t + k, index);
            }
        }
        if (!a.load) write(address, buffer, a.bytes);
        if (a.mode == Access::Post) base(a.n) += a.m == 31 ? a.bytes : s.x[a.m];
        return resume;
    }

    if (a.kind == Access::Ordered && !a.load) std::atomic_thread_fence(std::memory_order_release);
    if (a.load) {
        read(address, buffer, a.bytes);
        for (u32 k = 0; k < (a.pair ? 2u : 1u); k++) {
            const u32 r = k ? a.t2 : a.t;
            if (a.vector) {
                s.v[r][0] = s.v[r][1] = 0;
                std::memcpy(s.v[r], buffer + k * each, each);
            } else {
                u64 value = 0;
                std::memcpy(&value, buffer + k * each, each);
                if (a.sign) value = static_cast<u64>(Signed(value, static_cast<u32>(each * 8)));
                if (a.sign == 2) value = static_cast<u32>(value);
                set(r, value);
            }
        }
    } else {
        for (u32 k = 0; k < (a.pair ? 2u : 1u); k++) {
            const u32 r = k ? a.t2 : a.t;
            const u64 value = a.vector ? 0 : get(r);
            std::memcpy(buffer + k * each, a.vector ? static_cast<const void*>(s.v[r]) : &value, each);
        }
        write(address, buffer, a.bytes);
    }
    if (a.kind == Access::Ordered) std::atomic_thread_fence(std::memory_order_seq_cst);
    if (a.mode == Access::Post || a.mode == Access::Pre) base(a.n) += static_cast<u64>(a.offset);
    return resume;
}

} // namespace Hinoki
