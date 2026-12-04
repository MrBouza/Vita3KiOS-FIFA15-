// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
//
// This program is free software; you can redistribute it and/or modify
// it under the terms of the GNU General Public License as published by
// the Free Software Foundation; either version 2 of the License, or
// (at your option) any later version.
//
// This program is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the
// GNU General Public License for more details.
//
// You should have received a copy of the GNU General Public License along
// with this program; if not, write to the Free Software Foundation, Inc.,
// 51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.

#pragma once

// The byte stream save states are written in. Each part of the emulator writes its own section
// (a tag, a version and a length), so a reader can check what it gets and skip what it doesn't
// know. The sectioned layout follows PPSSPP's save states, and the inventory approach (what lives
// in C++ objects rather than guest memory) follows the experimental quick states of Vita3K
// Enhanced (Unofficial) by mohawku-bit.

#include <cstdint>
#include <cstring>
#include <optional>
#include <string>
#include <type_traits>
#include <vector>

namespace state {

// Four characters as a section tag
constexpr uint32_t tag(const char (&name)[5]) {
    return static_cast<uint32_t>(static_cast<uint8_t>(name[0])) | (static_cast<uint32_t>(static_cast<uint8_t>(name[1])) << 8)
        | (static_cast<uint32_t>(static_cast<uint8_t>(name[2])) << 16) | (static_cast<uint32_t>(static_cast<uint8_t>(name[3])) << 24);
}

class Writer {
public:
    std::vector<uint8_t> data;

    void raw(const void *src, size_t size) {
        const size_t at = data.size();
        data.resize(at + size);
        if (size)
            std::memcpy(data.data() + at, src, size);
    }

    template <typename T>
        requires std::is_trivially_copyable_v<T>
    void pod(const T &value) {
        raw(&value, sizeof(T));
    }

    void u8(uint8_t v) { pod(v); }
    void u16(uint16_t v) { pod(v); }
    void u32(uint32_t v) { pod(v); }
    void i32(int32_t v) { pod(v); }
    void u64(uint64_t v) { pod(v); }
    void i64(int64_t v) { pod(v); }
    void f32(float v) { pod(v); }
    void b(bool v) { u8(v ? 1 : 0); }
    // How many items follow (Reader::count reads it back): always 64 bits
    void count(uint64_t n) { u64(n); }

    void str(const std::string &s) {
        u32(static_cast<uint32_t>(s.size()));
        raw(s.data(), s.size());
    }

    void bytes(const void *src, size_t size) {
        u64(size);
        raw(src, size);
    }
    void bytes(const std::vector<uint8_t> &v) { bytes(v.data(), v.size()); }

    template <typename T>
        requires std::is_trivially_copyable_v<T>
    void pods(const std::vector<T> &v) {
        u64(v.size());
        raw(v.data(), v.size() * sizeof(T));
    }

    // Starts a section; end_section() writes its length
    size_t begin_section(uint32_t section_tag, uint32_t version) {
        u32(section_tag);
        u32(version);
        const size_t length_at = data.size();
        u64(0);
        return length_at;
    }
    void end_section(size_t length_at) {
        const uint64_t length = data.size() - (length_at + sizeof(uint64_t));
        std::memcpy(data.data() + length_at, &length, sizeof(length));
    }
};

class Reader {
public:
    Reader(const uint8_t *data, size_t size)
        : data(data)
        , size(size) {}
    explicit Reader(const std::vector<uint8_t> &v)
        : Reader(v.data(), v.size()) {}

    // The first problem met, empty while everything read fine
    const std::string &error() const { return why; }
    bool ok() const { return why.empty(); }
    void fail(const std::string &reason) {
        if (why.empty())
            why = reason;
        pos = size;
    }
    size_t position() const { return pos; }
    size_t remaining() const { return size - pos; }
    bool at_end() const { return pos >= size; }

    bool raw(void *dst, size_t n) {
        if (n > remaining()) {
            fail("the state ends early");
            if (n)
                std::memset(dst, 0, n);
            return false;
        }
        if (n)
            std::memcpy(dst, data + pos, n);
        pos += n;
        return true;
    }
    // A view of the next n bytes, or null
    const uint8_t *view(size_t n) {
        if (n > remaining()) {
            fail("the state ends early");
            return nullptr;
        }
        const uint8_t *at = data + pos;
        pos += n;
        return at;
    }

    template <typename T>
        requires std::is_trivially_copyable_v<T>
    T pod() {
        T value{};
        raw(&value, sizeof(T));
        return value;
    }
    template <typename T>
        requires std::is_trivially_copyable_v<T>
    void pod(T &value) {
        raw(&value, sizeof(T));
    }

    uint8_t u8() { return pod<uint8_t>(); }
    uint16_t u16() { return pod<uint16_t>(); }
    uint32_t u32() { return pod<uint32_t>(); }
    int32_t i32() { return pod<int32_t>(); }
    uint64_t u64() { return pod<uint64_t>(); }
    int64_t i64() { return pod<int64_t>(); }
    float f32() { return pod<float>(); }
    bool b() { return u8() != 0; }

    // A count of items of item_size bytes each that the rest of the state can hold
    uint64_t count(size_t item_size) {
        const uint64_t n = u64();
        if (item_size && n > remaining() / item_size) {
            fail("a count in the state is too large");
            return 0;
        }
        return n;
    }

    std::string str() {
        const uint32_t n = u32();
        if (n > remaining()) {
            fail("a name in the state is too long");
            return {};
        }
        std::string s(reinterpret_cast<const char *>(data + pos), n);
        pos += n;
        return s;
    }

    std::vector<uint8_t> bytes() {
        const uint64_t n = count(1);
        std::vector<uint8_t> v(n);
        raw(v.data(), n);
        return v;
    }

    template <typename T>
        requires std::is_trivially_copyable_v<T>
    std::vector<T> pods() {
        const uint64_t n = count(sizeof(T));
        std::vector<T> v(n);
        raw(v.data(), n * sizeof(T));
        return v;
    }

    struct Section {
        uint32_t tag = 0;
        uint32_t version = 0;
        size_t end = 0;
    };

    // The next section's header, or nothing at the end of the state
    std::optional<Section> next_section() {
        if (at_end() || !ok())
            return std::nullopt;
        Section s;
        s.tag = u32();
        s.version = u32();
        const uint64_t length = u64();
        if (!ok() || length > remaining()) {
            fail("a section of the state is cut short");
            return std::nullopt;
        }
        s.end = pos + length;
        return s;
    }

    // After reading a section: checks it was read exactly, and moves to its end
    bool finish_section(const Section &s) {
        if (!ok())
            return false;
        if (pos > s.end) {
            fail("a section of the state was read past its end");
            return false;
        }
        pos = s.end;
        return true;
    }
    void skip_section(const Section &s) { pos = s.end; }

private:
    const uint8_t *data;
    size_t size;
    size_t pos = 0;
    std::string why;
};

} // namespace state
