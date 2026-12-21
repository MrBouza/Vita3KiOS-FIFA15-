// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <algorithm>
#include <array>
#include <chrono>
#include <cstdint>
#include <cstdlib>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <functional>
#include <map>
#include <miniz.h>
#include <set>
#include <stdexcept>
#include <string>
#include <vector>

namespace nand_import {
namespace fs = std::filesystem;
inline const std::map<std::string, std::string> regions{
    { "00008202", "Japan" }, { "00008f02", "USA" }, { "00009802", "Europe" },
    { "0000a102", "China" }, { "0000a902", "Korea" }, { "0000b102", "Taiwan" }
};
inline bool hex(const std::string &s, size_t n) {
    return s.size() == n && s.find_first_not_of("0123456789abcdef") == std::string::npos;
}
inline fs::path title_root(const fs::path &user) {
    return user / "nand" / std::string(32, '0') / "title";
}
struct Result {
    size_t added{}, skipped{}, invalid{};
    std::map<std::string, std::vector<fs::path>> homes;
    std::string issue;
};

// The frontend can read compressed system content and prepare encrypted NCCH
// with the same configured console keys as a normal import. Never modify an
// existing installation. Only staged files may be prepared.
using Prepare = std::function<std::string(const fs::path &, bool compressed, uint64_t title)>;

inline void verify(const fs::path &file, const std::string &low, const Prepare &prepare, bool staged) {
    std::array<unsigned char, 512> h{};
    std::ifstream in(file, std::ios::binary);
    if (!in.read(reinterpret_cast<char *>(h.data()), h.size()))
        throw std::runtime_error("Incomplete .app header.");
    in.close();
    const auto high = file.parent_path().parent_path().parent_path().filename().string();
    const uint64_t tid = std::stoull(high + low, nullptr, 16);
    if (std::memcmp(h.data(), "Z3DS", 4) == 0 && prepare) {
        const auto error = prepare(file, true, tid);
        if (!error.empty())
            throw std::runtime_error(error);
        return;
    }
    if (std::memcmp(h.data() + 0x100, "NCCH", 4))
        throw std::runtime_error("Unrecognized .app format. Expected an extracted 3DS system title.");
    if (high == "00040030" && regions.count(low)) {
        uint64_t program = 0;
        std::memcpy(&program, h.data() + 0x118, sizeof(program));
        if (program != tid)
            throw std::runtime_error("HOME Menu region does not match the title folder.");
    }
    if (!(h[0x18f] & 4)) {
        if (!staged || !prepare)
            throw std::runtime_error("Encrypted .app requires your 3DS keys.");
        const auto error = prepare(file, false, tid);
        if (!error.empty())
            throw std::runtime_error(error);
        verify(file, low, {}, false);
    }
}

// Import immutable system content only. Never unpack arbitrary paths, save
// data, console identifiers, account files, tickets, or the SD card.
inline Result install(const char *path, const fs::path &user, const Prepare &prepare = {}) {
    mz_zip_archive zip{};
    if (!mz_zip_reader_init_file(&zip, path, 0))
        throw std::runtime_error("Could not open the NAND ZIP. Check that it is downloaded and readable.");
    struct Close {
        mz_zip_archive *z;
        ~Close() { mz_zip_reader_end(z); }
    } close{ &zip };
    const auto count = mz_zip_reader_get_num_files(&zip);
    if (!count || count > 65536)
        throw std::runtime_error("Invalid NAND archive size.");
    fs::create_directories(user);
    const auto stamp = std::chrono::steady_clock::now().time_since_epoch().count();
    const auto pattern = user / (".nand-import-" + std::to_string(stamp));
    if (!fs::create_directory(pattern))
        throw std::runtime_error("Could not create the import folder.");
    struct Cleanup {
        fs::path root;
        ~Cleanup() {
            std::error_code ec;
            fs::remove_all(root, ec);
        }
    } stage{ pattern };
    const std::set<std::string> allowed{ "00040010", "0004001b", "00040030", "0004009b", "000400db", "00040130", "00040138" };
    std::set<fs::path> files, titles;
    Result result;
    std::set<fs::path> invalid;
    std::string source;
    uint64_t total = 0;
    for (mz_uint i = 0; i < count; ++i) {
        mz_zip_archive_file_stat info{};
        if (!mz_zip_reader_file_stat(&zip, i, &info))
            throw std::runtime_error("Broken ZIP index.");
        if (info.m_is_directory)
            continue;
        std::string name(info.m_filename);
        std::replace(name.begin(), name.end(), '\\', '/');
        if (name.empty() || name.size() + 1 != mz_zip_reader_get_filename(&zip, i, nullptr, 0) || name.front() == '/' || (name.size() > 1 && name[1] == ':'))
            throw std::runtime_error("Unexpected path in NAND archive.");
        for (auto &c : name)
            if (c >= 'A' && c <= 'Z')
                c += 'a' - 'A';
        std::vector<std::string> parts;
        for (const auto &part : fs::path(name)) {
            if (part == "..")
                throw std::runtime_error("Unexpected path in NAND archive.");
            if (part != ".")
                parts.push_back(part.string());
        }
        if (parts.size() < 4 || std::find(parts.begin(), parts.end(), "__macosx") != parts.end())
            continue;
        const auto t = parts.size() - 4;
        const auto &hi = parts[t];
        const auto &lo = parts[t + 1];
        const auto &leaf = parts.back();
        if ((t && parts[t - 1] != "title") || parts[t + 2] != "content" || !allowed.count(hi) || !hex(lo, 8) || leaf.size() != 12 || !hex(leaf.substr(0, 8), 8) || (leaf.substr(8) != ".app" && leaf.substr(8) != ".tmd"))
            continue;
        std::string prefix;
        for (size_t j = 0; j < t; ++j)
            prefix += parts[j] + "/";
        if (files.empty())
            source = prefix;
        else if (prefix != source)
            throw std::runtime_error("Import one NAND at a time.");
        const fs::path title = fs::path(hi) / lo;
        const auto rel = title / "content" / leaf;
        if (!files.insert(rel).second || info.m_uncomp_size > (512ULL << 20) || (total += info.m_uncomp_size) > (2ULL << 30) || files.size() > 8192)
            throw std::runtime_error("Duplicate or oversized NAND content.");
        auto reject = [&](const std::string &reason) {
            invalid.insert(title);
            const bool home = hi == "00040030" && regions.count(lo);
            if (home || result.issue.empty())
                result.issue = (home ? "HOME Menu (" + regions.at(lo) + ")" : hi + lo) + " / " + leaf + " — " + reason;
        };
        if (info.m_uncomp_size < 512) {
            if (leaf.ends_with(".app"))
                reject("Incomplete .app header.");
            continue;
        }
        const auto output = stage.root / rel;
        fs::create_directories(output.parent_path());
        if (!mz_zip_reader_extract_to_file(&zip, i, output.c_str(), 0))
            throw std::runtime_error("Could not extract NAND content. Check the ZIP and free storage.");
        if (output.extension() == ".app") {
            try {
                verify(output, lo, prepare, true);
            } catch (const std::runtime_error &error) {
                // Never install a partial title with a dangling content reference.
                reject(error.what());
                continue;
            }
            titles.insert(title);
        }
    }
    for (const auto &title : invalid)
        titles.erase(title);
    result.invalid = invalid.size();
    if (titles.empty() && result.invalid)
        throw std::runtime_error(result.issue);
    if (titles.empty())
        throw std::runtime_error("No system titles found. Use an extracted nand/title or nand/<ID>/title folder, not a raw NAND image.");
    const auto root = title_root(user);
    std::vector<fs::path> moved;
    moved.reserve(files.size());
    try {
        for (const auto &title : titles) {
            const auto dst = root / title;
            const auto content = dst / "content";
            for (auto dir = content; dir != user; dir = dir.parent_path())
                if (fs::is_symlink(dir))
                    throw std::runtime_error("Unexpected link in NAND folder.");
            // The emulator can create data/ or an empty content/ before installation.
            // Only add files to empty content directories. Never replace a title or save.
            if (fs::exists(content) && !fs::is_empty(content)) {
                ++result.skipped;
            } else {
                // Publish the entire content directory in one same-volume rename.
                // A killed import cannot leave half a title blocking the next attempt.
                fs::create_directories(dst);
                auto target = content;
                fs::rename(stage.root / title / "content", target);
                moved.push_back(std::move(target));
                ++result.added;
            }
            auto low = title.filename().string();
            if (title.parent_path() == "00040030" && regions.count(low) && fs::is_directory(dst / "content") && !fs::is_symlink(dst / "content")) {
                for (const auto &e : fs::directory_iterator(dst / "content")) {
                    if (e.is_symlink() || !e.is_regular_file() || e.path().extension() != ".app")
                        continue;
                    try {
                        verify(e.path(), low, prepare, false);
                    } catch (const std::runtime_error &) {
                        continue;
                    }
                    result.homes[low].push_back(e.path());
                }
            }
        }
    } catch (...) {
        for (const auto &dst : moved) {
            std::error_code ec;
            fs::remove_all(dst, ec);
        }
        throw;
    }
    return result;
}
} // namespace nand_import
