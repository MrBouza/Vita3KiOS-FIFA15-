// SPDX-License-Identifier: GPL-2.0-or-later
#include "../../vita3k/ios/n3ds/azahar/hinoki/home_catalog.h"
#include <cassert>
#include <chrono>

int main() {
    namespace fs = std::filesystem;
    auto root = fs::temp_directory_path() / ("hinoki-" + std::to_string(std::chrono::steady_clock::now().time_since_epoch().count()));
    assert(fs::create_directory(root));
    const auto game = root / "cart.3ds";
    std::ofstream(game) << "fixture";
    auto add = [&](std::string id, std::string kind, fs::path file = {}) {
        fs::create_directory(root / id);
        std::ofstream(root / id / "info.txt") << "id=" << id << "\nkind=" << kind << "\nfile=" << file.string()
                                              << "\ntitle_id=" << id << "\ncustom_title=Test\naddress=example\n";
    };
    add("0004000000123400", "cart", game);
    add("0004000000123500", "installed");
    add("0004000000123600", "cart", root / "gone");
    add("0004003000008F02", "nand", game);
    add("0004000E00123400", "installed");
    add("ARTICBASE", "artic");
    add("3DSX0123456789AB", "homebrew", game);
    auto entries = Hinoki::ReadHomeTitles(root);
    assert(entries.size() == 4);
    constexpr std::uint64_t cart = 0x0004000000123400ULL, installed = cart + 256;
    auto &catalog = Hinoki::home_catalog;
    catalog.Begin(entries);
    assert(catalog.Find(cart)->name == "Test");
    std::vector<std::uint64_t> ids{ installed };
    catalog.Append(ids);
    catalog.Append(ids);
    assert(ids.size() == 4 && !catalog.Select(0));
    assert(catalog.Select(cart) && catalog.Select(installed));
    assert(catalog.End() == "0004000000123400");
    assert(!catalog.Find(cart) && !catalog.Select(cart));
    assert(catalog.End().empty());
    for (auto &[key, item] : entries) {
        catalog.Begin(Hinoki::ReadHomeTitles(root));
        assert(catalog.Select(key));
        assert(catalog.End() == item.id);
    }
    assert(fs::file_size(game) == 7);
    fs::remove_all(root);
}
