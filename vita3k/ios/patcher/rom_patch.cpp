// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// IPS, IPS32, UPS and BPS patches (xdelta goes to xdelta_patch.cpp). Game files can be gigabytes, so
// nothing big is read whole: the patch is mapped, the source and the output are read and written in
// blocks.

#include "rom_patch.h"
#include "xdelta_patch.h"

#include <algorithm>
#include <array>
#include <cstdlib>
#include <cstring>
#include <string>
#include <vector>

#include <fcntl.h>
#include <sys/mman.h>
#include <sys/stat.h>
#include <unistd.h>

namespace {

constexpr size_t BLOCK = 4 * 1024 * 1024;

struct Crc32 {
    std::array<uint32_t, 256> table{};
    Crc32() {
        for (uint32_t i = 0; i < 256; i++) {
            uint32_t c = i;
            for (int k = 0; k < 8; k++)
                c = (c & 1) ? 0xEDB88320u ^ (c >> 1) : c >> 1;
            table[i] = c;
        }
    }
    uint32_t update(uint32_t crc, const uint8_t *data, size_t size) const {
        crc = ~crc;
        for (size_t i = 0; i < size; i++)
            crc = table[(crc ^ data[i]) & 0xFF] ^ (crc >> 8);
        return ~crc;
    }
};

const Crc32 &crc_table() {
    static const Crc32 table;
    return table;
}

struct Failure {
    std::string message;
};

struct Mapped {
    const uint8_t *data = nullptr;
    size_t size = 0;
    int fd = -1;
    ~Mapped() {
        if (data && size)
            munmap(const_cast<uint8_t *>(data), size);
        if (fd >= 0)
            close(fd);
    }
};

void open_mapped(Mapped &m, const char *path) {
    m.fd = open(path, O_RDONLY);
    if (m.fd < 0)
        throw Failure{ "The patch file couldn't be opened." };
    struct stat st = {};
    if (fstat(m.fd, &st) != 0 || st.st_size <= 0)
        throw Failure{ "The patch file is empty." };
    m.size = static_cast<size_t>(st.st_size);
    void *p = mmap(nullptr, m.size, PROT_READ, MAP_PRIVATE, m.fd, 0);
    if (p == MAP_FAILED) {
        m.size = 0;
        throw Failure{ "The patch file couldn't be read." };
    }
    m.data = static_cast<const uint8_t *>(p);
}

struct Job {
    const char *source_path;
    const char *output_path;
    void (*progress)(void *, uint64_t, uint64_t);
    void *context;
    const volatile int *cancel;
    int source = -1;
    int output = -1;
    uint64_t source_size = 0;
    uint64_t steps_total = 1;
    uint64_t last_report = 0;

    ~Job() {
        if (source >= 0)
            close(source);
        if (output >= 0)
            close(output);
    }

    void check_cancel() const {
        if (cancel && *cancel)
            throw Failure{ "Cancelled." };
    }

    void report(uint64_t done) {
        if (!progress || (done - last_report < BLOCK && done < steps_total))
            return;
        last_report = done;
        progress(context, std::min(done, steps_total), steps_total);
    }

    void open_files() {
        source = open(source_path, O_RDONLY);
        if (source < 0)
            throw Failure{ "The original file couldn't be opened." };
        struct stat st = {};
        fstat(source, &st);
        source_size = static_cast<uint64_t>(st.st_size);
        output = open(output_path, O_RDWR | O_CREAT | O_TRUNC, 0644);
        if (output < 0)
            throw Failure{ "The patched file couldn't be created (is the phone full?)." };
    }

    void read_at(int fd, uint8_t *dst, size_t size, uint64_t offset) const {
        while (size) {
            const ssize_t got = pread(fd, dst, size, static_cast<off_t>(offset));
            if (got <= 0)
                throw Failure{ "A file couldn't be read." };
            dst += got;
            size -= static_cast<size_t>(got);
            offset += static_cast<uint64_t>(got);
        }
    }

    void write_at(const uint8_t *src, size_t size, uint64_t offset) const {
        while (size) {
            const ssize_t put = pwrite(output, src, size, static_cast<off_t>(offset));
            if (put <= 0)
                throw Failure{ "The patched file couldn't be written (is the phone full?)." };
            src += put;
            size -= static_cast<size_t>(put);
            offset += static_cast<uint64_t>(put);
        }
    }

    // CRC-32 of a whole file
    uint32_t crc_of(int fd, uint64_t size) {
        std::vector<uint8_t> buffer(BLOCK);
        uint32_t crc = 0;
        for (uint64_t at = 0; at < size;) {
            check_cancel();
            const size_t n = static_cast<size_t>(std::min<uint64_t>(BLOCK, size - at));
            read_at(fd, buffer.data(), n, at);
            crc = crc_table().update(crc, buffer.data(), n);
            at += n;
        }
        return crc;
    }

    // The output starts as a copy of the source (IPS and UPS change it in place)
    void copy_source() {
        std::vector<uint8_t> buffer(BLOCK);
        for (uint64_t at = 0; at < source_size;) {
            check_cancel();
            const size_t n = static_cast<size_t>(std::min<uint64_t>(BLOCK, source_size - at));
            read_at(source, buffer.data(), n, at);
            write_at(buffer.data(), n, at);
            at += n;
        }
    }
};

uint32_t read_le32(const uint8_t *p) {
    return uint32_t(p[0]) | uint32_t(p[1]) << 8 | uint32_t(p[2]) << 16 | uint32_t(p[3]) << 24;
}

// UPS and BPS numbers: 7 bits a byte, the last byte has the top bit set
uint64_t read_number(const Mapped &patch, size_t &at, size_t end) {
    uint64_t data = 0, shift = 1;
    for (int i = 0; i < 10; i++) {
        if (at >= end)
            throw Failure{ "The patch file is damaged or cut short." };
        const uint8_t x = patch.data[at++];
        data += (x & 0x7F) * shift;
        if (x & 0x80)
            return data;
        shift <<= 7;
        data += shift;
    }
    throw Failure{ "The patch file is damaged." };
}

const char *WRONG_FILE = "This patch was made for a different file: the one you picked doesn't match it. Use the exact file the patch was made for (same game, version, region and format: a .cci and a .cia of the same game are different files).";
const char *BAD_PATCH = "The patch file is damaged or incomplete (its checksum doesn't match). Download it again.";
const char *BAD_RESULT = "The patched file came out different from what the patch expects. The original file probably isn't the exact one the patch was made for.";

void apply_ips(Job &job, const Mapped &patch, bool ips32) {
    job.open_files();
    job.steps_total = patch.size;
    job.copy_source();
    const size_t offset_bytes = ips32 ? 4 : 3;
    size_t at = 5; // after "PATCH" or "IPS32"
    std::vector<uint8_t> fill;
    for (;;) {
        job.check_cancel();
        job.report(at);
        if (at + offset_bytes > patch.size)
            throw Failure{ "The patch file is cut short (no end marker)." };
        const uint8_t *p = patch.data + at;
        if (!ips32 && std::memcmp(p, "EOF", 3) == 0) {
            at += 3;
            break;
        }
        if (ips32 && std::memcmp(p, "EEOF", 4) == 0) {
            at += 4;
            break;
        }
        uint64_t offset = 0;
        for (size_t i = 0; i < offset_bytes; i++)
            offset = offset << 8 | p[i];
        at += offset_bytes;
        if (at + 2 > patch.size)
            throw Failure{ "The patch file is cut short." };
        size_t size = size_t(patch.data[at]) << 8 | patch.data[at + 1];
        at += 2;
        if (size) {
            if (at + size > patch.size)
                throw Failure{ "The patch file is cut short." };
            job.write_at(patch.data + at, size, offset);
            at += size;
        } else {
            // a run of one byte
            if (at + 3 > patch.size)
                throw Failure{ "The patch file is cut short." };
            size = size_t(patch.data[at]) << 8 | patch.data[at + 1];
            fill.assign(size, patch.data[at + 2]);
            at += 3;
            job.write_at(fill.data(), size, offset);
        }
    }
    // Lunar IPS: a size to cut the file to, after the end marker
    if (!ips32 && at + 3 == patch.size) {
        const uint64_t cut = uint64_t(patch.data[at]) << 16 | uint64_t(patch.data[at + 1]) << 8 | patch.data[at + 2];
        if (ftruncate(job.output, static_cast<off_t>(cut)) != 0)
            throw Failure{ "The patched file couldn't be written." };
    }
}

void apply_ups(Job &job, const Mapped &patch) {
    if (patch.size < 4 + 12)
        throw Failure{ BAD_PATCH };
    const size_t end = patch.size - 12;
    if (crc_table().update(0, patch.data, patch.size - 4) != read_le32(patch.data + patch.size - 4))
        throw Failure{ BAD_PATCH };
    size_t at = 4;
    uint64_t in_size = read_number(patch, at, end);
    uint64_t out_size = read_number(patch, at, end);
    uint32_t in_crc = read_le32(patch.data + end);
    uint32_t out_crc = read_le32(patch.data + end + 4);
    job.open_files();
    job.steps_total = patch.size;
    const uint32_t source_crc = job.crc_of(job.source, job.source_size);
    // a UPS patch also turns the patched file back into the original
    if (job.source_size == out_size && source_crc == out_crc && !(job.source_size == in_size && source_crc == in_crc)) {
        std::swap(in_size, out_size);
        std::swap(in_crc, out_crc);
    }
    if (job.source_size != in_size || source_crc != in_crc)
        throw Failure{ WRONG_FILE };
    job.copy_source();
    if (ftruncate(job.output, static_cast<off_t>(out_size)) != 0)
        throw Failure{ "The patched file couldn't be written (is the phone full?)." };
    std::vector<uint8_t> buffer;
    uint64_t position = 0;
    while (at < end) {
        job.check_cancel();
        job.report(at);
        position += read_number(patch, at, end);
        // XOR bytes up to a zero (which ends the run and moves one byte on)
        const size_t start = at;
        while (at < end && patch.data[at] != 0)
            at++;
        const size_t run = at - start;
        if (run) {
            const uint64_t inside = position < out_size ? std::min<uint64_t>(run, out_size - position) : 0;
            buffer.resize(run);
            if (inside)
                job.read_at(job.output, buffer.data(), static_cast<size_t>(inside), position);
            for (size_t i = 0; i < inside; i++)
                buffer[i] ^= patch.data[start + i];
            if (inside)
                job.write_at(buffer.data(), static_cast<size_t>(inside), position);
        }
        position += run + 1;
        at++; // the zero
    }
    if (job.crc_of(job.output, out_size) != out_crc)
        throw Failure{ BAD_RESULT };
}

void apply_bps(Job &job, const Mapped &patch) {
    if (patch.size < 4 + 12)
        throw Failure{ BAD_PATCH };
    const size_t end = patch.size - 12;
    if (crc_table().update(0, patch.data, patch.size - 4) != read_le32(patch.data + patch.size - 4))
        throw Failure{ BAD_PATCH };
    size_t at = 4;
    const uint64_t source_size = read_number(patch, at, end);
    const uint64_t target_size = read_number(patch, at, end);
    const uint64_t metadata = read_number(patch, at, end);
    if (metadata > end - at)
        throw Failure{ BAD_PATCH };
    at += static_cast<size_t>(metadata);
    const uint32_t source_crc = read_le32(patch.data + end);
    const uint32_t target_crc = read_le32(patch.data + end + 4);
    job.open_files();
    job.steps_total = patch.size;
    if (job.source_size != source_size || job.crc_of(job.source, job.source_size) != source_crc)
        throw Failure{ WRONG_FILE };

    // The output is written front to back through a buffer; TargetCopy reads back what was written
    std::vector<uint8_t> pending;
    pending.reserve(BLOCK);
    uint64_t flushed = 0, out = 0;
    auto flush = [&] {
        if (!pending.empty()) {
            job.write_at(pending.data(), pending.size(), flushed);
            flushed += pending.size();
            pending.clear();
        }
    };
    auto put = [&](const uint8_t *data, size_t size) {
        if (out + size > target_size)
            throw Failure{ BAD_PATCH };
        pending.insert(pending.end(), data, data + size);
        out += size;
        if (pending.size() >= BLOCK)
            flush();
    };
    std::vector<uint8_t> buffer;
    int64_t source_rel = 0, target_rel = 0;
    while (at < end) {
        job.check_cancel();
        job.report(at);
        const uint64_t data = read_number(patch, at, end);
        const uint64_t length = (data >> 2) + 1;
        switch (data & 3) {
        case 0: { // SourceRead: the source's bytes at the same place
            for (uint64_t done = 0; done < length;) {
                const size_t n = static_cast<size_t>(std::min<uint64_t>(BLOCK, length - done));
                if (out + done + n > job.source_size)
                    throw Failure{ BAD_PATCH };
                buffer.resize(n);
                job.read_at(job.source, buffer.data(), n, out + done);
                done += n;
                put(buffer.data(), n);
            }
            break;
        }
        case 1: // TargetRead: bytes from the patch
            if (length > end - at)
                throw Failure{ BAD_PATCH };
            put(patch.data + at, static_cast<size_t>(length));
            at += static_cast<size_t>(length);
            break;
        case 2: { // SourceCopy: bytes from elsewhere in the source
            const uint64_t d = read_number(patch, at, end);
            source_rel += (d & 1 ? -1 : 1) * static_cast<int64_t>(d >> 1);
            if (source_rel < 0 || static_cast<uint64_t>(source_rel) + length > job.source_size)
                throw Failure{ BAD_PATCH };
            for (uint64_t done = 0; done < length;) {
                const size_t n = static_cast<size_t>(std::min<uint64_t>(BLOCK, length - done));
                buffer.resize(n);
                job.read_at(job.source, buffer.data(), n, static_cast<uint64_t>(source_rel) + done);
                done += n;
                put(buffer.data(), n);
            }
            source_rel += static_cast<int64_t>(length);
            break;
        }
        default: { // TargetCopy: bytes already written (may overlap what it writes: a repeating run)
            const uint64_t d = read_number(patch, at, end);
            target_rel += (d & 1 ? -1 : 1) * static_cast<int64_t>(d >> 1);
            if (target_rel < 0 || static_cast<uint64_t>(target_rel) >= out)
                throw Failure{ BAD_PATCH };
            flush();
            const uint64_t distance = out - static_cast<uint64_t>(target_rel);
            if (distance >= length) {
                for (uint64_t done = 0; done < length;) {
                    const size_t n = static_cast<size_t>(std::min<uint64_t>(BLOCK, length - done));
                    buffer.resize(n);
                    job.read_at(job.output, buffer.data(), n, static_cast<uint64_t>(target_rel) + done);
                    done += n;
                    put(buffer.data(), n);
                }
            } else {
                // the last `distance` bytes, repeated
                std::vector<uint8_t> pattern(static_cast<size_t>(distance));
                job.read_at(job.output, pattern.data(), pattern.size(), static_cast<uint64_t>(target_rel));
                buffer.resize(static_cast<size_t>(std::min<uint64_t>(length, BLOCK)));
                for (uint64_t done = 0; done < length;) {
                    const size_t n = static_cast<size_t>(std::min<uint64_t>(buffer.size(), length - done));
                    for (size_t i = 0; i < n; i++)
                        buffer[i] = pattern[static_cast<size_t>((done + i) % distance)];
                    done += n;
                    put(buffer.data(), n);
                }
            }
            target_rel += static_cast<int64_t>(length);
            break;
        }
        }
    }
    flush();
    if (out != target_size || job.crc_of(job.output, target_size) != target_crc)
        throw Failure{ BAD_RESULT };
}

char *copy_message(const std::string &text) {
    char *s = static_cast<char *>(std::malloc(text.size() + 1));
    if (s)
        std::memcpy(s, text.c_str(), text.size() + 1);
    return s;
}

} // namespace

extern "C" const char *v3k_patch_format(const char *patch) {
    const int fd = open(patch, O_RDONLY);
    if (fd < 0)
        return nullptr;
    uint8_t head[5] = {};
    const ssize_t got = read(fd, head, sizeof(head));
    close(fd);
    if (got >= 3 && head[0] == 0xD6 && head[1] == 0xC3 && head[2] == 0xC4)
        return "xdelta";
    if (got >= 5 && std::memcmp(head, "IPS32", 5) == 0)
        return "IPS32";
    if (got >= 5 && std::memcmp(head, "PATCH", 5) == 0)
        return "IPS";
    if (got >= 4 && std::memcmp(head, "UPS1", 4) == 0)
        return "UPS";
    if (got >= 4 && std::memcmp(head, "BPS1", 4) == 0)
        return "BPS";
    return nullptr;
}

extern "C" int v3k_patch_apply(const char *source, const char *patch, const char *output,
    void (*progress)(void *context, uint64_t done, uint64_t total), void *context,
    const volatile int *cancel, char **message) {
    if (message)
        *message = nullptr;
    const char *format = v3k_patch_format(patch);
    if (format && std::strcmp(format, "xdelta") == 0)
        return v3k_xdelta_apply(source, patch, output, progress, context, cancel, message);
    try {
        if (!format)
            throw Failure{ "This isn't a patch Hinoki can read. It applies xdelta (.xdelta, .vcdiff), IPS, UPS and BPS patches." };
        Mapped mapped;
        open_mapped(mapped, patch);
        Job job{ source, output, progress, context, cancel };
        if (std::strcmp(format, "IPS") == 0)
            apply_ips(job, mapped, false);
        else if (std::strcmp(format, "IPS32") == 0)
            apply_ips(job, mapped, true);
        else if (std::strcmp(format, "UPS") == 0)
            apply_ups(job, mapped);
        else
            apply_bps(job, mapped);
        if (fsync(job.output) != 0)
            throw Failure{ "The patched file couldn't be written (is the phone full?)." };
        if (progress)
            progress(context, job.steps_total, job.steps_total);
        return 0;
    } catch (const Failure &failure) {
        unlink(output);
        if (message)
            *message = copy_message(failure.message);
        return 1;
    } catch (const std::exception &) {
        unlink(output);
        if (message)
            *message = copy_message("The patch couldn't be applied (out of memory?).");
        return 1;
    }
}
