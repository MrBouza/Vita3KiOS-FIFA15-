// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once
#include <algorithm>
#include <charconv>
#include <chrono>
#include <cstdint>
#include <filesystem>
#include <fstream>
#include <map>
#include <mutex>
#include <optional>
#include <string>
#include <vector>

namespace Hinoki {
struct HomeEntry {
    std::string id, name, file;
    bool installed;
};

using HomeTitles = std::map<std::uint64_t, HomeEntry>;

// Snapshot only the library metadata. Never install a fake TMD or redirect
// writable SD paths to a cartridge. Artwork is read on demand by NCCH.
inline HomeTitles ReadHomeTitles(const std::filesystem::path& library) {
    namespace fs = std::filesystem;
    HomeTitles titles;
    std::map<std::string, HomeEntry> shortcuts;
    std::error_code ec;
    for (fs::directory_iterator it(library, ec), end; !ec && it != end; it.increment(ec)) {
        std::error_code err;
        const auto folder = it->path();
        const auto info = folder / "info.txt";
        if (!fs::is_directory(it->symlink_status(err)) ||
            !fs::is_regular_file(fs::symlink_status(info, err)) || fs::file_size(info,err)>65536)
            continue;
        std::ifstream in(info);
        std::map<std::string,std::string> fields;
        for (std::string line; std::getline(in,line);) {
            const auto sep=line.find('=');
            if (sep!=std::string::npos) fields[line.substr(0,sep)]=line.substr(sep+1);
        }
        auto& id=fields["id"];
        auto& kind=fields["kind"];
        if (id.empty() || id.size()>32 || id!=folder.filename().string() ||
            id.find_first_not_of("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ")!=std::string::npos)
            continue;
        HomeEntry item{id,fields["custom_title"],fields["file"],kind=="installed"};
        if(item.name.empty()) item.name=fields["title"].empty()?id:fields["title"];
        if(kind=="artic" && id=="ARTICBASE" && !fields["address"].empty()) {
            item.file.clear();
            shortcuts.emplace(id,item);
            continue;
        }
        if (!item.installed && ((kind!="cart" && kind!="homebrew") ||
            !fs::is_regular_file(fs::symlink_status(item.file,err)))) continue;
        if (kind=="homebrew" || (kind=="cart" && id.starts_with("3DSX"))) {
            shortcuts.emplace(id,item);
            continue;
        }
        if (id.size()!=16 || fields["title_id"]!=id) continue;
        std::uint64_t tid=0;
        auto parsed=std::from_chars(id.data(),id.data()+id.size(),tid,16);
        if(parsed.ptr==id.data()+id.size() && parsed.ec==std::errc{} &&
            (tid>>32==0x40000 || tid>>32==0x40002)) titles.emplace(tid,item);
    }
    // Assign stable SD application IDs to titles without a usable program ID.
    for (const auto& [id,item]:shortcuts) {
        std::uint32_t hash=2166136261u;
        for(unsigned char c:id) hash=(hash^c)*16777619u;
        for(unsigned n=0;n<65536;++n) {
            auto key=0x000400000E000000ULL | (((hash+n)&0xffffu)<<8);
            if(titles.emplace(key,item).second) break;
        }
    }
    return titles;
}

class HomeCatalog {
    std::mutex lock;
    HomeTitles titles;
    std::string pending;
    std::chrono::steady_clock::time_point selected{};
    bool awake = false;
public:
    void Begin(HomeTitles entries) {
        std::lock_guard guard(lock);
        titles=std::move(entries);
        pending.clear();
        awake=false;
    }
    template<class List>
    void Append(List& ids) {
        std::lock_guard guard(lock);
        for(const auto& [tid,item]:titles)
            if(!item.installed && std::find(ids.begin(),ids.end(),tid)==ids.end()) ids.push_back(tid);
    }
    std::optional<HomeEntry> Find(std::uint64_t tid) {
        std::lock_guard guard(lock);
        auto it=titles.find(tid);
        if(it==titles.end()) return {};
        return it->second;
    }
    bool Select(std::uint64_t tid) {
        std::lock_guard guard(lock);
        auto it=titles.find(tid);
        if(it==titles.end()) return false;
        if(pending.empty()) {
            pending=it->second.id;
            selected=std::chrono::steady_clock::now();
        }
        return true;
    }
    // HOME woke the game it had started: its splash is over. False when none is waiting.
    bool Wake() {
        std::lock_guard guard(lock);
        if(pending.empty()) return false;
        awake=true;
        return true;
    }
    bool Launching() {
        std::lock_guard guard(lock);
        return !pending.empty();
    }
    // Time to leave HOME for the game: HOME said so, or its splash has been up long enough
    bool LaunchDue() {
        std::lock_guard guard(lock);
        return !pending.empty() && (awake ||
            std::chrono::steady_clock::now()-selected > std::chrono::milliseconds(1800));
    }
    std::string End() {
        std::lock_guard guard(lock);
        titles.clear();
        awake=false;
        std::string id;
        pending.swap(id);
        return id;
    }
};
inline HomeCatalog home_catalog;
} // namespace Hinoki
