// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

#include "archive_7z.h"

extern "C" {
#include <7z.h>
#include <7zAlloc.h>
#include <7zCrc.h>
#include <7zFile.h>
}

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <mutex>
#include <string>
#include <vector>

namespace fs = std::filesystem;

namespace {

bool fail(char **message, const std::string &text) {
    if (message)
        *message = strdup(text.c_str());
    return false;
}

// 7z names are UTF-16
std::string utf8(const std::vector<UInt16> &name) {
    std::string out;
    for (size_t i = 0; i < name.size() && name[i] != 0; i++) {
        uint32_t c = name[i];
        if (c >= 0xD800 && c <= 0xDBFF && i + 1 < name.size() && name[i + 1] >= 0xDC00 && name[i + 1] <= 0xDFFF) {
            c = 0x10000 + ((c - 0xD800) << 10) + (name[i + 1] - 0xDC00);
            i++;
        }
        if (c < 0x80) {
            out += static_cast<char>(c);
        } else if (c < 0x800) {
            out += static_cast<char>(0xC0 | (c >> 6));
            out += static_cast<char>(0x80 | (c & 0x3F));
        } else if (c < 0x10000) {
            out += static_cast<char>(0xE0 | (c >> 12));
            out += static_cast<char>(0x80 | ((c >> 6) & 0x3F));
            out += static_cast<char>(0x80 | (c & 0x3F));
        } else {
            out += static_cast<char>(0xF0 | (c >> 18));
            out += static_cast<char>(0x80 | ((c >> 12) & 0x3F));
            out += static_cast<char>(0x80 | ((c >> 6) & 0x3F));
            out += static_cast<char>(0x80 | (c & 0x3F));
        }
    }
    return out;
}

// A name from the archive as a path under the destination, or empty when it would leave it
fs::path safe_path(const fs::path &root, std::string name) {
    for (auto &c : name)
        if (c == '\\')
            c = '/';
    fs::path relative;
    for (const auto &part : fs::path(name)) {
        const std::string text = part.string();
        if (text.empty() || text == "." || text == "/")
            continue;
        if (text == ".." || part.has_root_name())
            return {};
        relative /= part;
    }
    return relative.empty() ? fs::path() : root / relative;
}

std::string explain(SRes res) {
    switch (res) {
    case SZ_ERROR_UNSUPPORTED: return "This .7z uses a compression method Hinoki can't unpack (or it's password-protected).";
    case SZ_ERROR_CRC: return "The archive is damaged (a checksum doesn't match). Download it again.";
    case SZ_ERROR_MEM: return "Not enough memory to unpack this archive.";
    case SZ_ERROR_NO_ARCHIVE: return "That isn't a .7z archive.";
    case SZ_ERROR_ARCHIVE:
    case SZ_ERROR_DATA:
    case SZ_ERROR_INPUT_EOF: return "The archive is damaged or incomplete. Download it again.";
    default: return "The archive couldn't be unpacked (7z error " + std::to_string(res) + ").";
    }
}

} // namespace

extern "C" bool v3k_is_7z(const char *path) {
    if (!path)
        return false;
    std::ifstream in(path, std::ios::binary);
    char magic[6] = {};
    in.read(magic, 6);
    static const char signature[6] = { '7', 'z', '\xBC', '\xAF', '\x27', '\x1C' };
    return in.gcount() == 6 && std::memcmp(magic, signature, 6) == 0;
}

extern "C" bool v3k_un7z(const char *archive, const char *destination, char **message) {
    if (message)
        *message = nullptr;
    if (!archive || !destination)
        return fail(message, "Nothing to unpack.");
    static std::once_flag crc_table;
    std::call_once(crc_table, [] { CrcGenerateTable(); });

    ISzAlloc alloc = { SzAlloc, SzFree };
    ISzAlloc alloc_temp = { SzAllocTemp, SzFreeTemp };

    CFileInStream archive_stream;
    if (InFile_Open(&archive_stream.file, archive) != 0)
        return fail(message, "The archive can't be opened.");
    FileInStream_CreateVTable(&archive_stream);
    archive_stream.wres = 0;

    CLookToRead2 look;
    LookToRead2_CreateVTable(&look, False);
    constexpr size_t input_size = 1 << 18;
    look.buf = static_cast<Byte *>(ISzAlloc_Alloc(&alloc, input_size));
    if (!look.buf) {
        File_Close(&archive_stream.file);
        return fail(message, explain(SZ_ERROR_MEM));
    }
    look.bufSize = input_size;
    look.realStream = &archive_stream.vt;
    LookToRead2_INIT(&look)

        CSzArEx db;
    SzArEx_Init(&db);
    UInt32 block_index = 0xFFFFFFFF;
    Byte *out_buffer = nullptr;
    size_t out_buffer_size = 0;
    struct Cleanup {
        CSzArEx &db;
        ISzAlloc &alloc;
        CLookToRead2 &look;
        CFileInStream &stream;
        Byte *&out;
        ~Cleanup() {
            ISzAlloc_Free(&alloc, out);
            SzArEx_Free(&db, &alloc);
            ISzAlloc_Free(&alloc, look.buf);
            File_Close(&stream.file);
        }
    } cleanup{ db, alloc, look, archive_stream, out_buffer };

    SRes res = SzArEx_Open(&db, &look.vt, &alloc, &alloc_temp);
    if (res != SZ_OK)
        return fail(message, explain(res));

    const fs::path root = fs::path(destination);
    std::error_code ec;
    fs::create_directories(root, ec);
    std::vector<UInt16> name;
    size_t written = 0;
    for (UInt32 i = 0; i < db.NumFiles; i++) {
        const size_t length = SzArEx_GetFileNameUtf16(&db, i, nullptr);
        name.assign(length + 1, 0);
        SzArEx_GetFileNameUtf16(&db, i, name.data());
        const fs::path out = safe_path(root, utf8(name));
        if (out.empty())
            continue; // a name pointing outside the folder: skipped
        if (SzArEx_IsDir(&db, i)) {
            fs::create_directories(out, ec);
            continue;
        }
        // A solid block is unpacked whole into memory: refuse what a phone can't hold
        const UInt32 folder = db.FileToFolder[i];
        if (folder != static_cast<UInt32>(-1) && SzAr_GetFolderUnpackSize(&db.db, folder) > (static_cast<UInt64>(1) << 30))
            return fail(message, "This .7z packs more than 1 GB in one block, too much to unpack on a phone. Unpack it on a computer and add the folder instead.");
        size_t offset = 0, size = 0;
        res = SzArEx_Extract(&db, &look.vt, i, &block_index, &out_buffer, &out_buffer_size, &offset, &size, &alloc, &alloc_temp);
        if (res != SZ_OK)
            return fail(message, explain(res));
        fs::create_directories(out.parent_path(), ec);
        std::FILE *file = std::fopen(out.string().c_str(), "wb");
        if (!file)
            return fail(message, "A file of the archive can't be written: " + out.filename().string());
        const bool ok = size == 0 || std::fwrite(out_buffer + offset, 1, size, file) == size;
        const bool closed = std::fclose(file) == 0;
        if (!ok || !closed)
            return fail(message, "A file of the archive can't be written (is the storage full?).");
        written++;
    }
    if (written == 0)
        return fail(message, "The archive has no files.");
    return true;
}
