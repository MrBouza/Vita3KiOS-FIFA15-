// SPDX-License-Identifier: GPL-3.0-or-later
// c++ -std=c++20 -pthread .ci/tests/drive.cpp -o /tmp/drive && /tmp/drive
#include "../eden/DriveReader.h"
#include <array>
#include <cassert>
#include <cstdlib>
#include <thread>
#include <vector>

int main() {
    char path[] = "/tmp/hinoki-drive-XXXXXX";
    int fd = mkstemp(path);
    assert(fd >= 0);
    constexpr std::size_t boundary = 1ULL << 32;
    auto put = [&](off_t offset, const auto& value) {
        assert(pwrite(fd, &value, sizeof(value), offset) == sizeof(value));
    };
    put(0, "PFS0");
    put(4, 1U);
    put(8, 4U);
    put(24, boundary);
    put(40, "rom");
    put(boundary - 2, "ABCD");
    assert(ftruncate(fd, boundary + 44) == 0);
    HKDriveReader reader(path);
    assert(reader.Ready(false) && !reader.Ready(true));
    HKDriveReader cached(path);
    cached.EnableCache();
    // Seed both a normal page and a short final page with consecutive reads.
    std::uint8_t prefix[4];
    for (const auto offset : {std::size_t{0}, boundary}) {
        assert(cached.Read(prefix, 2, offset) == 2);
        assert(cached.Read(prefix+2, 2, offset+2) == 2);
        assert(cached.Read(prefix, 4, offset) == 4);
        assert(!std::memcmp(prefix, offset ? "CD\0\0" : "PFS0", 4));
    }
    std::vector<std::thread> workers;
    for (int i = 0; i < 8; ++i) {
        workers.emplace_back([&, i] {
            std::uint8_t data[4];
            for (int j = 0; j < 1000; ++j) {
                assert(cached.Read(data, 4, i % 2 ? boundary - 2 : 0) == 4);
                assert(!std::memcmp(data, i % 2 ? "ABCD" : "PFS0", 4));
            }
        });
    }
    for (auto& worker : workers)
        worker.join();
    std::vector<std::uint8_t> buf(2 * 1024 * 1024 + 1);
    assert(reader.Read(buf.data(), buf.size(), 0) == buf.size());
    assert(reader.Read(buf.data(), SIZE_MAX, boundary + 43) == 1);
    assert(reader.Read(buf.data(), 1, SIZE_MAX) == 0);
    assert(cached.Read(buf.data(), SIZE_MAX, boundary + 43) == 1);
    for (std::size_t offset : {boundary-2, boundary, boundary+1, boundary+43, boundary+44, SIZE_MAX}) {
        for (std::size_t length : {0,1,3,4096,4097}) {
            std::array<std::uint8_t, 4097> a{}, b{};
            assert(reader.Read(a.data(),length,offset) == cached.Read(b.data(),length,offset));
            assert(a == b);
        }
    }
    put(16, UINT64_MAX);
    assert(!reader.Ready(false));
    put(16, 0ULL);
    assert(ftruncate(fd, 50) == 0);
    assert(!reader.Ready(false) && !HKDriveReader(path).Ready(false));
    assert(reader.Read(buf.data(), 100, 42) == 8);
    for (off_t base : {0, 4096}) {
        assert(ftruncate(fd, 0) == 0);
        put(base + 0x100, "HEAD");
        put(base + 0x130, 0x200ULL);
        put(base + 0x200, "HFS0");
        put(base + 0x204, 1U);
        put(base + 0x208, 8U);
        put(base + 0x218, 1ULL);
        put(base + 0x250, "secure");
        put(base + 0x258, 'x');
        assert(HKDriveReader(path).Ready(true));
        put(base + 0x130, UINT64_MAX);
        assert(!HKDriveReader(path).Ready(true));
    }
    close(fd);
    unlink(path);
    assert(!HKDriveReader(path).Ready(false));
}
