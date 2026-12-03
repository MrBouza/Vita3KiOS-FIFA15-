// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

#include "xdelta_patch.h"

// (the C headers xdelta3.h includes, first and outside extern "C": libc++'s versions of them hold C++)
#include <errno.h>
#include <stdarg.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
extern "C" {
#include <xdelta3.h>
}

#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

#include <cerrno>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <memory>
#include <string>
#include <vector>

namespace {

struct Fd {
    int fd = -1;
    explicit Fd(int value)
        : fd(value) {}
    ~Fd() {
        if (fd >= 0)
            close(fd);
    }
    Fd(const Fd &) = delete;
    Fd &operator=(const Fd &) = delete;
};

int fail(char **message, const std::string &text) {
    if (message)
        *message = strdup(text.c_str());
    return 1;
}

bool write_all(int fd, const uint8_t *data, size_t size) {
    while (size > 0) {
        const ssize_t done = write(fd, data, size);
        if (done < 0) {
            if (errno == EINTR)
                continue;
            return false;
        }
        data += done;
        size -= static_cast<size_t>(done);
    }
    return true;
}

// Reads up to size bytes at offset (fewer only at the end of the file)
ssize_t read_at(int fd, uint8_t *data, size_t size, uint64_t offset) {
    size_t got = 0;
    while (got < size) {
        const ssize_t done = pread(fd, data + got, size - got, static_cast<off_t>(offset + got));
        if (done < 0) {
            if (errno == EINTR)
                continue;
            return -1;
        }
        if (done == 0)
            break;
        got += static_cast<size_t>(done);
    }
    return static_cast<ssize_t>(got);
}

std::string explain(int ret, xd3_stream &stream) {
    const char *detail = stream.msg ? stream.msg : xd3_strerror(ret);
    const std::string text = detail ? detail : "";
    if (text.find("source input required") != std::string::npos)
        return "This patch needs the original file: choose it too.";
    if (text.find("checksum") != std::string::npos || text.find("source file too short") != std::string::npos
        || text.find("source") != std::string::npos)
        return "The patch doesn't fit this file: it was made for a different version or region of the game, "
               "or the file is already patched or not the kind the patch asks for (a .cci instead of a .cia, "
               "or a decrypted copy). ("
            + text + ")";
    if (ret == XD3_INVALID_INPUT || text.find("magic") != std::string::npos || text.find("header") != std::string::npos)
        return "That isn't an xdelta patch, or it's damaged. (" + text + ")";
    return "The patch couldn't be applied: " + (text.empty() ? std::to_string(ret) : text);
}

} // namespace

extern "C" int v3k_xdelta_apply(const char *source_path, const char *patch_path, const char *output_path,
    void (*progress)(void *context, uint64_t done, uint64_t total), void *context,
    const volatile int *cancel, char **message) {
    if (message)
        *message = nullptr;
    if (!patch_path || !output_path)
        return fail(message, "Choose a patch.");

    Fd patch(open(patch_path, O_RDONLY | O_CLOEXEC));
    if (patch.fd < 0)
        return fail(message, std::string("The patch can't be opened: ") + strerror(errno));
    struct stat patch_info = {};
    fstat(patch.fd, &patch_info);
    const uint64_t patch_size = static_cast<uint64_t>(patch_info.st_size);

    Fd source(source_path && *source_path ? open(source_path, O_RDONLY | O_CLOEXEC) : -1);
    if (source_path && *source_path && source.fd < 0)
        return fail(message, std::string("The original file can't be opened: ") + strerror(errno));
    uint64_t source_size = 0;
    if (source.fd >= 0) {
        struct stat source_info = {};
        fstat(source.fd, &source_info);
        source_size = static_cast<uint64_t>(source_info.st_size);
    }

    const std::string temp_path = std::string(output_path) + ".patching";
    Fd out(open(temp_path.c_str(), O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644));
    if (out.fd < 0)
        return fail(message, std::string("The patched file can't be written: ") + strerror(errno));
    // the output is removed unless the patch went through
    bool keep = false;
    struct Cleanup {
        const std::string &path;
        bool &keep;
        ~Cleanup() {
            if (!keep)
                unlink(path.c_str());
        }
    } cleanup{ temp_path, keep };

    xd3_config config;
    xd3_init_config(&config, 0);
    // room for the largest windows the xdelta3 tool makes (-W up to 16 MiB)
    config.winsize = XD3_DEFAULT_WINSIZE;
    xd3_stream stream;
    std::memset(&stream, 0, sizeof(stream));
    if (const int ret = xd3_config_stream(&stream, &config); ret != 0)
        return fail(message, "The patcher couldn't start: " + std::string(stream.msg ? stream.msg : xd3_strerror(ret)));
    struct StreamGuard {
        xd3_stream &stream;
        ~StreamGuard() {
            xd3_close_stream(&stream);
            xd3_free_stream(&stream);
        }
    } stream_guard{ stream };

    // The original is read a block at a time, where the patch asks for it
    constexpr usize_t block_size = 1u << 22; // 4 MiB
    std::vector<uint8_t> block;
    xd3_source xsource;
    std::memset(&xsource, 0, sizeof(xsource));
    if (source.fd >= 0) {
        block.resize(block_size);
        xsource.blksize = block_size;
        xsource.curblk = block.data();
        const ssize_t first = read_at(source.fd, block.data(), block_size, 0);
        if (first < 0)
            return fail(message, std::string("The original file can't be read: ") + strerror(errno));
        xsource.onblk = static_cast<usize_t>(first);
        xsource.curblkno = 0;
        if (const int ret = xd3_set_source_and_size(&stream, &xsource, static_cast<xoff_t>(source_size)); ret != 0)
            return fail(message, explain(ret, stream));
    }

    std::vector<uint8_t> input(1u << 20);
    uint64_t read_total = 0;
    uint64_t written = 0;
    bool at_end = false;
    while (!at_end) {
        if (cancel && *cancel)
            return fail(message, "Cancelled.");
        const ssize_t got = read(patch.fd, input.data(), input.size());
        if (got < 0) {
            if (errno == EINTR)
                continue;
            return fail(message, std::string("The patch can't be read: ") + strerror(errno));
        }
        read_total += static_cast<uint64_t>(got);
        if (static_cast<size_t>(got) < input.size()) {
            at_end = true;
            xd3_set_flags(&stream, XD3_FLUSH | stream.flags);
        }
        xd3_avail_input(&stream, input.data(), static_cast<usize_t>(got));
        if (progress)
            progress(context, read_total, patch_size);

        bool need_input = false;
        while (!need_input) {
            const int ret = xd3_decode_input(&stream);
            switch (ret) {
            case XD3_INPUT:
                need_input = true;
                break;
            case XD3_OUTPUT:
                if (!write_all(out.fd, stream.next_out, stream.avail_out))
                    return fail(message, std::string("The patched file can't be written (is the storage full?): ") + strerror(errno));
                written += stream.avail_out;
                xd3_consume_output(&stream);
                break;
            case XD3_GETSRCBLK: {
                if (source.fd < 0)
                    return fail(message, "This patch needs the original file: choose it too.");
                const uint64_t offset = static_cast<uint64_t>(xsource.getblkno) * block_size;
                const ssize_t n = read_at(source.fd, block.data(), block_size, offset);
                if (n < 0)
                    return fail(message, std::string("The original file can't be read: ") + strerror(errno));
                xsource.curblkno = xsource.getblkno;
                xsource.onblk = static_cast<usize_t>(n);
                xsource.curblk = block.data();
                break;
            }
            case XD3_GOTHEADER:
            case XD3_WINSTART:
            case XD3_WINFINISH:
                if (cancel && *cancel)
                    return fail(message, "Cancelled.");
                break;
            default:
                return fail(message, explain(ret, stream));
            }
        }
    }

    if (written == 0)
        return fail(message, "That isn't an xdelta patch, or it's empty.");
    // The patch must end between two windows: one cut off part way (an unfinished download) would
    // otherwise give a shorter file that looks fine
    if (stream.dec_state != DEC_WININD || stream.avail_in != 0)
        return fail(message, "The patch is incomplete (cut off part way, maybe an unfinished download). Download it again.");
    if (fsync(out.fd) != 0 || close(out.fd) != 0) {
        out.fd = -1;
        return fail(message, std::string("The patched file can't be written (is the storage full?): ") + strerror(errno));
    }
    out.fd = -1;
    if (rename(temp_path.c_str(), output_path) != 0)
        return fail(message, std::string("The patched file can't be saved: ") + strerror(errno));
    keep = true;
    return 0;
}
