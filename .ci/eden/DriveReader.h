// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once

#include <algorithm>
#include <array>
#include <atomic>
#include <memory>
#include <mutex>
#include <cerrno>
#include <cstdint>
#include <cstring>
#include <fcntl.h>
#include <string>
#include <sys/stat.h>
#include <unistd.h>

// One descriptor per boot image. Access is positional, including concurrent
// reads from the loader and filesystem services. Never map removable media.
class HKDriveReader final {
public:
    explicit HKDriveReader(const std::string& path) : fd(::open(path.c_str(), O_RDONLY | O_CLOEXEC | O_NONBLOCK)) {
        struct stat info{};
        if (fd >= 0 && ::fstat(fd, &info) == 0 && S_ISREG(info.st_mode) && info.st_size > 0)
            size = static_cast<std::size_t>(info.st_size);
    }
    ~HKDriveReader() {
        if (fd >= 0)
            ::close(fd);
    }
    HKDriveReader(const HKDriveReader&) = delete;
    HKDriveReader& operator=(const HKDriveReader&) = delete;

    std::size_t Size() const { return size; }

    // Enable only after validation on a read-only game image. Large transfers,
    // cross-page reads and contention bypass the cache. No lock held across I/O.
    void EnableCache() { pages = std::make_unique<Cache>(); }

    std::size_t Read(std::uint8_t* dst, std::size_t count, std::size_t offset) const {
        if (!pages || !dst || !count || offset >= size || count > 4096)
            return ReadRaw(dst, count, offset);
        // Read ahead only when the previous small request ended here.
        // Sparse asset lookups should cost exactly the requested bytes.
        count = std::min(count, size - offset);
        const bool sequential = nextOffset.exchange(offset + count, std::memory_order_relaxed) == offset;
        const auto base = offset - offset % pageSize;
        const auto pos = offset - base;
        if (pos + count > pageSize) return ReadRaw(dst, count, offset);
        auto& page = (*pages)[(base / pageSize) % pages->size()];
        {
            std::unique_lock lock(page.mutex, std::try_to_lock);
            if (!lock) return ReadRaw(dst, count, offset);
            if (page.base == base) {
                std::memcpy(dst, page.data.data() + pos, count);
                return count;
            }
        }
        if (!sequential) return ReadRaw(dst, count, offset);
        return Fill(page, base, pos, dst, count);
    }

private:
    static constexpr std::size_t pageSize = 16384;
    struct Page {
        std::mutex mutex;
        std::size_t base = SIZE_MAX;
        std::array<std::uint8_t, pageSize> data;
    };
    using Cache = std::array<Page, 16>;
    std::unique_ptr<Cache> pages;
    mutable std::atomic<std::size_t> nextOffset{SIZE_MAX};
    std::size_t Fill(Page& page, std::size_t base, std::size_t pos, std::uint8_t* dst,
                     std::size_t count) const {
        std::array<std::uint8_t, pageSize> local;
        auto length = std::min(pageSize, size - base);
        if (ReadRaw(local.data(), length, base) != length)
            return ReadRaw(dst, count, base + pos);
        std::memcpy(dst, local.data() + pos, count);
        std::unique_lock lock(page.mutex, std::try_to_lock);
        if (lock) {
            std::memcpy(page.data.data(), local.data(), length);
            page.base = base;
        }
        return count;
    }

    std::size_t ReadRaw(std::uint8_t* dst, std::size_t count, std::size_t offset) const {
        static_assert(sizeof(off_t) >= 8 && sizeof(std::size_t) >= 8);
        if (!dst || offset >= size)
            return 0;
        count = std::min(count, size - offset);
        std::size_t done = 0;
        while (done < count) {
            const auto chunk = std::min<std::size_t>(count - done, 1024 * 1024);
            const auto n = ::pread(fd, dst + done, chunk, static_cast<off_t>(offset + done));
            if (n < 0 && errno == EINTR)
                continue;
            if (n <= 0)
                break;
            done += static_cast<std::size_t>(n);
        }
        return done;
    }

public:
    // Check only outer container boundaries. The core handles content parsing.
    bool Ready(bool xci) const {
        std::uint8_t header[16]{};
        if (!size || Read(header, 1, size - 1) != 1)
            return false;
        std::size_t table = 0;
        if (xci) {
            // Match both gamecard layouts handled by XCI::TryReadHeader.
            auto has_header = [&](std::size_t base) {
                return Read(header, 4, base + 0x100) == 4 && std::memcmp(header, "HEAD", 4) == 0;
            };
            const std::size_t base = has_header(0) ? 0 : 0x1000;
            if ((base && !has_header(base)) || Read(header, 8, base + 0x130) != 8)
                return false;
            std::uint64_t offset{};
            std::memcpy(&offset, header, 8);
            if (offset > size - base || offset < 0x200)
                return false;
            table = base + offset;
        }
        if (Read(header, 16, table) != 16 || std::memcmp(header, xci ? "HFS0" : "PFS0", 4) != 0)
            return false;
        // iOS is little endian. Bound the table before walking any entries.
        std::uint32_t count{}, strings{};
        std::memcpy(&count, header + 4, 4);
        std::memcpy(&strings, header + 8, 4);
        const std::size_t stride = xci ? 64 : 24;
        const auto start = table + 16 + stride * count + strings;
        if (!count || count > 65536 || !strings || start >= size)
            return false;
        struct Entry {
            std::uint64_t offset, length;
            std::uint32_t name, reserved;
        };
        static_assert(sizeof(Entry) == 24);
        std::uint8_t entries[64 * 64];
        for (unsigned i = 0; i < count;) {
            const auto batch = std::min(64U, count - i);
            const auto bytes = batch * stride;
            if (Read(entries, bytes, table + 16 + stride * i) != bytes)
                return false;
            for (unsigned j = 0; j < batch; ++j) {
                Entry e{};
                std::memcpy(&e, entries + j * stride, sizeof(e));
                if (e.name >= strings || e.offset > size - start || e.length > size - start - e.offset)
                    return false;
            }
            i += batch;
        }
        return true;
    }

private:
    const int fd;
    std::size_t size{};
};
