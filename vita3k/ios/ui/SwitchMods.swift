// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// A Switch game's mods. Each one has its own folder with romfs, exefs or cheats inside, under
// Eden/mods/<library ID>/. A mod that is turned off waits next door in Eden/mods-off/, where the core
// never looks. The core reads them when the game starts (HinokiHost.m).

import SwiftUI

/// The title ID of a Switch game: what the core read the last time it ran, or what its file says about
/// itself without any keys (its name, or the ticket inside an .nsp).
enum SwitchTitle {
    private static var cache: [String: String] = [:]
    private static let lock = NSLock()

    static func id(of game: GameApp) -> String? {
        guard game.isSwitch else { return nil }
        lock.lock()
        defer { lock.unlock() }
        // the library asks this for every game and every mod
        if let known = cache[game.id], !known.isEmpty { return known }
        if let known = UserDefaults.standard.string(forKey: "eden.program." + game.id) {
            cache[game.id] = known
            return known
        }
        if cache[game.id] != nil { return nil }
        let url = URL(fileURLWithPath: game.path)
        let found = inName(url.lastPathComponent) ?? inPackage(url)
        cache[game.id] = found ?? ""
        return found
    }

    /// Updates, DLC and a collection's games share the first 51 bits with the main title
    static func same(_ first: String, _ second: String) -> Bool {
        guard let a = UInt64(first, radix: 16), let b = UInt64(second, radix: 16) else { return false }
        return a & ~0x1FFF == b & ~0x1FFF
    }

    private static func inName(_ name: String) -> String? {
        guard let range = name.range(of: #"\[01[0-9A-Fa-f]{14}\]"#, options: .regularExpression) else { return nil }
        return String(name[range].dropFirst().dropLast()).uppercased()
    }

    /// An .nsp starts with a plain list of its files. A ticket is named after its title: 16 digits of
    /// title ID, then the key generation.
    static func inPackage(_ url: URL) -> String? {
        guard url.pathExtension.lowercased() == "nsp", let file = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? file.close() }
        guard let head = try? file.read(upToCount: 16), head.count == 16, head.prefix(4) == Data("PFS0".utf8) else { return nil }
        let number = { (at: Int) -> Int in (0..<4).reduce(0) { $0 | Int(head[head.startIndex + at + $1]) << (8 * $1) } }
        let files = number(4), names = number(8)
        guard files > 0, files <= 4096, names > 0, names <= 1 << 20,
              (try? file.seek(toOffset: UInt64(16 + files * 24))) != nil,
              let table = try? file.read(upToCount: names) else { return nil }
        for name in table.split(separator: 0).map({ String(decoding: $0, as: UTF8.self).uppercased() })
        where name.hasSuffix(".TIK") && name.count == 36 && name.hasPrefix("01") {
            let title = String(name.prefix(16))
            // an update's or a DLC's ticket in a merged file: not the game's own ID, but close enough to match
            if let value = UInt64(title, radix: 16) { return String(format: "%016llX", value & ~0x1FFF) }
        }
        return nil
    }
}

struct SwitchMod: Identifiable, Hashable {
    let name: String
    let enabled: Bool
    let bytes: Int64
    /// romfs, exefs, cheats
    let parts: [String]
    var id: String { name }
}

@MainActor
final class SwitchModsModel: ObservableObject {
    let game: GameApp
    @Published private(set) var mods: [SwitchMod] = []
    @Published var message: String?
    @Published private(set) var working = false

    init(game: GameApp) {
        self.game = game
    }

    nonisolated static func folder(_ game: GameApp, enabled: Bool) -> URL? {
        guard game.isSwitch, !game.id.contains("/") else { return nil }
        return FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Eden/\(enabled ? "mods" : "mods-off")/\(game.id)", isDirectory: true)
    }

    nonisolated static func list(_ game: GameApp) -> [SwitchMod] {
        let fm = FileManager.default
        return [true, false].flatMap { enabled -> [SwitchMod] in
            guard let root = folder(game, enabled: enabled) else { return [] }
            return ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles)) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
                .map { mod in
                    var bytes: Int64 = 0
                    if let files = fm.enumerator(at: mod, includingPropertiesForKeys: [.fileSizeKey]) {
                        while let file = files.nextObject() as? URL {
                            bytes += Int64((try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                        }
                    }
                    let parts = ((try? fm.contentsOfDirectory(atPath: mod.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
                    return SwitchMod(name: mod.lastPathComponent, enabled: enabled, bytes: bytes, parts: parts)
                }
        }
        .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func load() {
        let game = game
        Task {
            mods = await Task.detached { SwitchModsModel.list(game) }.value
        }
    }

    func set(_ mod: SwitchMod, enabled: Bool) {
        guard mod.enabled != enabled, let from = Self.folder(game, enabled: !enabled), let to = Self.folder(game, enabled: enabled) else { return }
        do {
            try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
            let target = to.appendingPathComponent(mod.name)
            if FileManager.default.fileExists(atPath: target.path) { try FileManager.default.removeItem(at: target) }
            try FileManager.default.moveItem(at: from.appendingPathComponent(mod.name), to: target)
        } catch {
            message = error.localizedDescription
        }
        load()
    }

    func delete(_ mod: SwitchMod) {
        if let folder = Self.folder(game, enabled: mod.enabled) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(mod.name))
        }
        ModCatalog.shared.forgetSwitchMod(mod.name, of: game)
        load()
    }

    func add(_ picked: URL) {
        guard !working else { return }
        working = true
        let game = game
        Task {
            let (_, text) = await Task.detached { SwitchModImport.add(picked, to: game) }.value
            message = text
            working = false
            load()
        }
    }
}

/// Takes a mod apart, however it was packed: romfs/ and exefs/ on their own, inside a named folder (or
/// several, one per option), below atmosphere/contents/<title ID>/, or loose .pchtxt and .ips patches.
enum SwitchModImport {
    private static let parts: Set<String> = ["romfs", "exefs", "cheats", "romfslite"]
    private static let wrappers: Set<String> = ["atmosphere", "contents", "titles", "mods", "load", "exefs_patches", "sxos", "eden", "yuzu", "ryujinx", "switch"]

    static func add(_ picked: URL, to game: GameApp, name: String? = nil) -> (Bool, String) {
        let fm = FileManager.default
        let access = picked.startAccessingSecurityScopedResource()
        defer { if access { picked.stopAccessingSecurityScopedResource() } }
        let work = fm.temporaryDirectory.appendingPathComponent("nx-mod-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        let own = clean(name ?? picked.deletingPathExtension().lastPathComponent)
        var source = picked
        let ext = picked.pathExtension.lowercased()
        do {
            if ext == "zip" || ext == "7z" || v3k_is_7z(picked.path) {
                var text: UnsafeMutablePointer<CChar>?
                let done = ext == "zip" ? v3k_unzip(picked.path, work.path, &text) : v3k_un7z(picked.path, work.path, &text)
                let problem = takeString(text) ?? ""
                guard done else { return (false, problem.isEmpty ? L("That archive couldn't be read.") : problem) }
                source = work
            } else if ext == "rar" {
                return (false, L("Hinoki can't open .rar files. Unpack it first (the Files app or a free app can), then pick the folder."))
            } else if ext == "pchtxt" || ext == "ips" {
                let exefs = work.appendingPathComponent("exefs", isDirectory: true)
                try fm.createDirectory(at: exefs, withIntermediateDirectories: true)
                try fm.copyItem(at: picked, to: exefs.appendingPathComponent(picked.lastPathComponent))
                source = work
            }
            var found = roots(in: source, title: SwitchTitle.id(of: game), fallback: own)
            guard !found.isEmpty else {
                return (false, L("No mod found there: a Switch mod has a romfs or exefs folder, or .pchtxt / .ips patches."))
            }
            if let name, found.count == 1 { found[0].name = clean(name) }
            // Several options in one download (60 FPS or no limit, say) would fight: the first one is on
            for (index, root) in found.enumerated() {
                guard let on = SwitchModsModel.folder(game, enabled: true), let off = SwitchModsModel.folder(game, enabled: false) else {
                    return (false, L("This game is not installed."))
                }
                let stage = work.appendingPathComponent("stage-\(index)", isDirectory: true)
                try fm.createDirectory(at: stage, withIntermediateDirectories: true)
                if root.loose {
                    try copy(root.url, to: stage.appendingPathComponent("exefs", isDirectory: true), only: ["pchtxt", "ips"])
                } else {
                    for entry in try fm.contentsOfDirectory(at: root.url, includingPropertiesForKeys: nil)
                    where parts.contains(entry.lastPathComponent.lowercased()) {
                        try copy(entry, to: stage.appendingPathComponent(entry.lastPathComponent.lowercased(), isDirectory: true), only: nil)
                    }
                }
                let target = (index == 0 ? on : off)
                try fm.createDirectory(at: target, withIntermediateDirectories: true)
                for old in [on, off] {
                    let path = old.appendingPathComponent(root.name)
                    if fm.fileExists(atPath: path.path) { try fm.removeItem(at: path) }
                }
                try fm.moveItem(at: stage, to: target.appendingPathComponent(root.name))
            }
            v3k_log_ui("Switch: added \(found.count) mod(s) to \(game.id) from \(picked.lastPathComponent)")
            return (true, found.count == 1
                ? L("Mod added. It loads the next time the game starts.")
                : L("This download has several versions. The first one is on; choose another one in the list if you prefer it."))
        } catch {
            return (false, L("The mod couldn't be copied:") + " " + error.localizedDescription)
        }
    }

    struct Root { let url: URL; var name: String; let loose: Bool }

    static func roots(in source: URL, title: String?, fallback: String) -> [Root] {
        let fm = FileManager.default
        var result: [Root] = []
        var names = Set<String>()
        var queue: [(URL, Int)] = [(source, 0)]
        while !queue.isEmpty {
            let (folder, depth) = queue.removeFirst()
            let entries = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])) ?? [])
                .filter { (try? $0.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true && $0.lastPathComponent != "__MACOSX" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
            let folders = entries.filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true }
            let whole = folders.contains { parts.contains($0.lastPathComponent.lowercased()) }
            let loose = !whole && entries.contains { ["pchtxt", "ips"].contains($0.pathExtension.lowercased()) }
            if whole || loose {
                // the nearest folder above with a name of its own
                var own = depth == 0 ? fallback : folder.lastPathComponent
                var up = folder
                while depth > 0, up.path != source.path, wrappers.contains(own.lowercased()) || isTitle(own) {
                    up = up.deletingLastPathComponent()
                    own = up.path == source.path ? fallback : up.lastPathComponent
                }
                own = clean(own)
                var unique = own, count = 2
                while !names.insert(unique.lowercased()).inserted { unique = "\(own) \(count)"; count += 1 }
                result.append(Root(url: folder, name: unique, loose: loose))
                continue
            }
            guard depth < 7 else { continue }
            for next in folders {
                let name = next.lastPathComponent
                if let title, isTitle(name), !SwitchTitle.same(name, title) { continue } // another game's
                queue.append((next, depth + 1))
            }
        }
        return result
    }

    static func isTitle(_ name: String) -> Bool {
        name.count == 16 && name.hasPrefix("01") && name.allSatisfy(\.isHexDigit)
    }

    static func clean(_ name: String) -> String {
        let kept = name.replacingOccurrences(of: #"[/\\:\x00-\x1F]"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: ". ").union(.whitespacesAndNewlines))
        return kept.isEmpty ? "Mod" : String(kept.prefix(80))
    }

    private static func copy(_ source: URL, to target: URL, only: Set<String>?) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        for entry in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            let info = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            let name = entry.lastPathComponent
            if info.isSymbolicLink == true || name == ".DS_Store" || name == "__MACOSX" { continue }
            if info.isDirectory == true {
                if only == nil { try copy(entry, to: target.appendingPathComponent(name, isDirectory: true), only: nil) }
            } else if only?.contains(entry.pathExtension.lowercased()) != false {
                try fm.copyItem(at: entry, to: target.appendingPathComponent(name))
            }
        }
    }
}

/// A Switch game's Mods page
struct SwitchModsView: View {
    @StateObject private var mods: SwitchModsModel
    @EnvironmentObject private var model: LibraryModel
    @State private var picking = false

    init(game: GameApp) {
        _mods = StateObject(wrappedValue: SwitchModsModel(game: game))
    }

    var body: some View {
        List {
            Section {
                ForEach(mods.mods) { mod in
                    Toggle(isOn: Binding(get: { mod.enabled }, set: { mods.set(mod, enabled: $0) })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(verbatim: mod.name)
                            Text(verbatim: mod.parts.joined(separator: ", ") + " · " + ByteCountFormatter.string(fromByteCount: mod.bytes, countStyle: .file))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { offsets in
                    for mod in offsets.map({ mods.mods[$0] }) { mods.delete(mod) }
                }
                if mods.mods.isEmpty {
                    Text("No mods yet.").foregroundStyle(.secondary)
                }
                if mods.working {
                    HStack { ProgressView(); Text("Adding the mod…").foregroundStyle(.secondary) }
                }
            } header: {
                Text("Installed")
            } footer: {
                Text("Changes apply the next time the game starts. Swipe a mod to delete it.")
            }
            Section {
                NavigationLink {
                    ModCatalogView(titleId: SwitchTitle.id(of: mods.game) ?? mods.game.id, game: mods.game)
                        .onDisappear { mods.load() }
                } label: {
                    Label("Find mods in the library", systemImage: "sparkles")
                }
                Button { picking = true } label: {
                    Label("Add a mod (zip, 7z, folder, .pchtxt or .ips)", systemImage: "shippingbox")
                }
                .disabled(mods.working)
            } footer: {
                Text("Mods for Atmosphère, yuzu and Ryujinx work as they are. A patch (.pchtxt, .ips) only does something with the exact game version it was made for.")
            }
        }
        .navigationTitle("Mods")
        .navigationBarTitleDisplayMode(.inline)
        .hinokiImporter(isPresented: $picking, types: [.zip, .folder, .item], multiple: false, purpose: .mod) { urls in
            if let first = urls.first { mods.add(first) }
        }
        .alert(mods.message ?? "", isPresented: Binding(get: { mods.message != nil }, set: { if !$0 { mods.message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .onAppear { mods.load() }
    }
}

/// A game's mods on a sheet, from its menu in the library: the same place for every system
struct GameModsSheet: View {
    let app: GameApp
    @EnvironmentObject private var model: LibraryModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatNavigationStack {
            Group {
                if app.isSwitch {
                    SwitchModsView(game: app)
                } else {
                    ModCatalogView(titleId: app.titleId, game: app, showsInstalled: true)
                }
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
