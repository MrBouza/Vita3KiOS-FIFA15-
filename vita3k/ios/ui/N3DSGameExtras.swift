// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// A 3DS game's updates and DLC, cheats and mods (its page in the library). Everything lands where
// Azahar looks for it: updates and DLC installed into the virtual SD card (from a .cia, like games),
// cheats in azahar/cheats/<title ID>.txt (Gateway format), mods in azahar/load/mods/<title ID>/
// (romfs/, exefs/, code.ips or code.bps: LayeredFS, read when the game starts).

import CryptoKit
import SwiftUI
import UniformTypeIdentifiers

struct N3DSExtras: Decodable {
    var update = false
    var dlc = false
    var updateBytes: Double = 0
    var dlcBytes: Double = 0
}

private func bytesText(_ bytes: Double) -> String {
    ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
}

private var n3dsUserFolder: URL? {
    takeString(v3k_n3ds_user_folder()).map { URL(fileURLWithPath: $0, isDirectory: true) }
}

/// A 3DS game's updates, saves, cheats and mods: shared by the page's rows (N3DSGameExtrasSections) and
/// the pickers and alerts, which the page attaches once (N3DSExtrasPresenters). Attached to the rows they
/// were copied onto every section of the Form: one tap opened several pickers at once and iOS closed them.
@MainActor
final class N3DSExtrasModel: ObservableObject {
    enum Picking { case update, mod, save }

    let app: GameApp
    @Published var extras = N3DSExtras()
    @Published var modSummary = ""
    @Published var hasModBackup = false
    @Published var cheatCount = 0
    @Published var message: String?
    @Published var confirmRemove: Bool? // true: DLC, false: update
    @Published var exported: URL?
    @Published var picking: Picking = .update
    @Published var importing = false

    init(app: GameApp) {
        self.app = app
    }

    func pick(_ what: Picking) {
        picking = what
        importing = true
    }

    var modFolder: URL? {
        n3dsUserFolder?.appendingPathComponent("load/mods/\(app.titleId.uppercased())", isDirectory: true)
    }

    private var modBackup: URL? {
        modFolder.map { $0.deletingLastPathComponent().appendingPathComponent(".\($0.lastPathComponent)-previous", isDirectory: true) }
    }

    func load() {
        if let json = takeString(v3k_n3ds_extras_json(app.titleId)), let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(N3DSExtras.self, from: data) {
            extras = decoded
        }
        cheatCount = N3DSCheatFile.load(app.titleId).count
        let fm = FileManager.default
        hasModBackup = modBackup.map { fm.fileExists(atPath: $0.path) } ?? false
        if let folder = modFolder, let entries = try? fm.contentsOfDirectory(atPath: folder.path), !entries.isEmpty {
            modSummary = entries.filter { !$0.hasPrefix(".") }.sorted().joined(separator: ", ")
        } else {
            modSummary = ""
        }
    }

    func picked(_ urls: [URL], library: LibraryModel) {
        guard let first = urls.first else { return }
        switch picking {
        case .update:
            library.enqueue(urls)
            // the queue installs in the background; look again in a moment
            for delay in [2.0, 8.0, 20.0] {
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in self?.load() }
            }
        case .mod:
            message = addMod(first)
            load()
        case .save:
            message = N3DSSaves.importSave(first, into: app)
        }
    }

    func removeMods() {
        guard !v3k_n3ds_running() else { message = L("Close the 3DS game before changing its mods."); return }
        if let folder = modFolder { try? FileManager.default.removeItem(at: folder) }
        if let backup = modBackup { try? FileManager.default.removeItem(at: backup) }
        load()
    }

    func restoreFileMods() {
        guard !v3k_n3ds_running(), let folder = modFolder, let backup = modBackup,
              v3k_exchange_mod_folders(folder.path, backup.path) else {
            message = L("The previous 3DS file mods couldn't be restored.")
            return
        }
        load()
    }

    /// Mutate a separate tree so an interrupted merge cannot replace half of an installed mod.
    private func installFileMods(_ target: URL, update: (URL) throws -> Void) throws {
        guard let backup = modBackup else { throw CocoaError(.fileNoSuchFile) }
        let fm = FileManager.default
        let stage = target.deletingLastPathComponent().appendingPathComponent(".import-\(UUID().uuidString)", isDirectory: true)
        var preserveStaging = false
        defer { if !preserveStaging { try? fm.removeItem(at: stage) } }
        if fm.fileExists(atPath: target.path) {
            try fm.copyItem(at: target, to: stage)
        } else {
            try fm.createDirectory(at: stage, withIntermediateDirectories: true)
        }
        try update(stage)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        guard v3k_exchange_mod_folders(target.path, stage.path) else { throw CocoaError(.fileWriteUnknown) }
        do {
            if fm.fileExists(atPath: backup.path) {
                guard v3k_exchange_mod_folders(stage.path, backup.path) else { throw CocoaError(.fileWriteUnknown) }
            } else {
                try fm.moveItem(at: stage, to: backup)
            }
        } catch {
            preserveStaging = !v3k_exchange_mod_folders(target.path, stage.path)
            throw error
        }
    }

    /// Finds the mod's root (the folder holding romfs/, exefs/ or a code patch) and merges it in
    func addMod(_ picked: URL) -> String {
        guard !v3k_n3ds_running() else { return L("Close the 3DS game before changing its mods.") }
        guard let target = modFolder else { return "The 3DS core isn't available." }
        let fm = FileManager.default
        let access = picked.startAccessingSecurityScopedResource()
        defer { if access { picked.stopAccessingSecurityScopedResource() } }
        let work = fm.temporaryDirectory.appendingPathComponent("3ds-mod-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: work) }
        var source = picked
        let ext = picked.pathExtension.lowercased()
        if ext == "ips" || ext == "bps" {
            // a code patch on its own: Azahar reads it as exefs/code.ips (or .bps)
            do {
                try installFileMods(target) { stage in
                    let exefs = stage.appendingPathComponent("exefs", isDirectory: true)
                    guard (try? exefs.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                        throw CocoaError(.fileWriteInvalidFileName)
                    }
                    try fm.createDirectory(at: exefs, withIntermediateDirectories: true)
                    let destination = exefs.appendingPathComponent("code.\(ext)")
                    if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                    try fm.copyItem(at: picked, to: destination)
                }
            } catch {
                return "The patch couldn't be copied: \(error.localizedDescription)"
            }
            v3k_log_ui("3DS: added a code patch to \(app.titleId) from \(picked.lastPathComponent)")
            return "Code patch added. It applies the next time \(app.title) starts."
        }
        if ext == "zip" {
            var text: UnsafeMutablePointer<CChar>?
            let ok = v3k_unzip(picked.path, work.path, &text)
            let problem = takeString(text) ?? ""
            guard ok else { return problem.isEmpty ? "That zip couldn't be read." : problem }
            source = work
        } else if ext == "7z" || v3k_is_7z(picked.path) {
            var text: UnsafeMutablePointer<CChar>?
            let ok = v3k_un7z(picked.path, work.path, &text)
            let problem = takeString(text) ?? ""
            guard ok else { return problem.isEmpty ? "That .7z couldn't be read." : problem }
            source = work
        }
        guard let root = Self.modRoot(in: source, titleId: app.titleId) else {
            return "No mod found there: a 3DS mod has a romfs or exefs folder (or code.ips / code.bps)."
        }
        do {
            try installFileMods(target) { stage in
                try merge(root, into: stage)
            }
        } catch {
            return "The mod couldn't be copied: \(error.localizedDescription)"
        }
        // Some mods bring textures too (load/textures/<ID>/, e.g. a HUD mod's own graphics): they go
        // where Azahar reads custom textures, and custom textures are turned on for this game
        var texturesNote = ""
        if let textures = Self.textureFolder(in: source, titleId: app.titleId), let user = n3dsUserFolder {
            let target = user.appendingPathComponent("load/textures/\(app.titleId.uppercased())", isDirectory: true)
            if (try? fm.createDirectory(at: target, withIntermediateDirectories: true)) != nil, (try? merge(textures, into: target)) != nil {
                v3k_n3ds_set_game_setting(app.titleId, "custom_textures", "1")
                texturesNote = " Its textures were added too, and custom textures are on for this game."
            }
        }
        v3k_log_ui("3DS: added a mod to \(app.titleId) from \(picked.lastPathComponent)")
        return "Mod added. It loads the next time \(app.title) starts.\(texturesNote)"
    }

    /// textures/<this game's title ID>/ anywhere in a mod (load/textures/<ID>/ as Azahar keeps them)
    static func textureFolder(in source: URL, titleId: String) -> URL? {
        let fm = FileManager.default
        let ownId = titleId.uppercased()
        var queue: [(URL, Int)] = [(source, 0)]
        while !queue.isEmpty {
            let (folder, depth) = queue.removeFirst()
            let entries = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
            for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                if folder.lastPathComponent.lowercased() == "textures" && entry.lastPathComponent.uppercased() == ownId {
                    return entry
                }
                if depth < 5 { queue.append((entry, depth + 1)) }
            }
        }
        return nil
    }

    /// The folder holding the mod's romfs/, exefs/ or code patch. Packs often wrap it (load/mods/<ID>/,
    /// luma/titles/<ID>/, a release folder) and some carry one folder per region: the one named with
    /// this game's title ID wins, and folders named with another title ID are left alone.
    static func modRoot(in source: URL, titleId: String) -> URL? {
        let fm = FileManager.default
        let markers: Set<String> = ["romfs", "exefs", "romfs_ext", "code.ips", "code.bps", "exheader.bin"]
        let ownId = titleId.uppercased()
        let isTitleId: (String) -> Bool = { name in
            name.count == 16 && name.allSatisfy { $0.isHexDigit }
        }
        var fallback: URL?
        var queue: [(URL, Int)] = [(source, 0)]
        while !queue.isEmpty {
            let (folder, depth) = queue.removeFirst()
            let entries = ((try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [])
                .sorted { $0.lastPathComponent < $1.lastPathComponent }
            if entries.contains(where: { markers.contains($0.lastPathComponent.lowercased()) }) {
                if folder.lastPathComponent.uppercased() == ownId { return folder }
                if fallback == nil { fallback = folder }
                continue
            }
            guard depth < 6 else { continue }
            for entry in entries where (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let name = entry.lastPathComponent.uppercased()
                // another game's (or region's) folder
                if isTitleId(name) && name != ownId { continue }
                queue.append((entry, depth + 1))
            }
        }
        return fallback
    }

    func merge(_ source: URL, into target: URL) throws {
        let fm = FileManager.default
        for entry in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) {
            let info = try entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            guard info.isSymbolicLink != true else { continue }
            let name = entry.lastPathComponent
            if name == ".DS_Store" || name == "__MACOSX" { continue }
            // folder names as Azahar expects them (romfs, exefs in lower case)
            let lowered = ["romfs", "exefs"].contains(name.lowercased()) ? name.lowercased() : name
            let destination = target.appendingPathComponent(lowered)
            guard (try? destination.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            if info.isDirectory == true {
                try fm.createDirectory(at: destination, withIntermediateDirectories: true)
                try merge(entry, into: destination)
            } else {
                if fm.fileExists(atPath: destination.path) { try fm.removeItem(at: destination) }
                try fm.copyItem(at: entry, to: destination)
            }
        }
    }
}

/// The pickers, share sheet and alerts of a 3DS game's page: attach once, to the page (not to its rows)
struct N3DSExtrasPresenters: ViewModifier {
    @ObservedObject var extras: N3DSExtrasModel
    @EnvironmentObject var library: LibraryModel

    func body(content: Content) -> some View {
        content
            .hinokiImporter(isPresented: $extras.importing,
                            types: extras.picking == .update ? [.item] : (extras.picking == .mod ? [.zip, .folder, .item] : [.zip, .folder]),
                            multiple: extras.picking == .update,
                            purpose: extras.picking == .update ? .install : (extras.picking == .mod ? .mod : .save)) { urls in
                extras.picked(urls, library: library)
            }
            .sheet(item: Binding(get: { extras.exported.map(ShareItem.init) }, set: { if $0 == nil { extras.exported = nil } })) { item in
                ShareSheet(items: [item.url])
            }
            .alert(extras.message ?? "", isPresented: Binding(get: { extras.message != nil }, set: { if !$0 { extras.message = nil } })) {
                Button("OK", role: .cancel) {}
            }
            .confirmationDialog(extras.confirmRemove == true ? "Remove the DLC?" : "Remove the update?",
                                isPresented: Binding(get: { extras.confirmRemove != nil }, set: { if !$0 { extras.confirmRemove = nil } }),
                                titleVisibility: .visible) {
                Button("Remove", role: .destructive) {
                    if let dlc = extras.confirmRemove { _ = v3k_n3ds_remove_extra(extras.app.titleId, dlc) }
                    extras.confirmRemove = nil
                    extras.load()
                }
            }
    }
}

/// The rows of a 3DS game's page (inside its Form). Only rows here: see N3DSExtrasPresenters
struct N3DSGameExtrasSections: View {
    @ObservedObject var extras: N3DSExtrasModel
    private var app: GameApp { extras.app }

    var body: some View {
        Section {
            NavigationLink {
                Form { N3DSInfoSections(app: app) }
                    .navigationTitle("Information & artwork")
                    .navigationBarTitleDisplayMode(.inline)
            } label: {
                Label("Information, name & artwork", systemImage: "info.circle")
            }
        }

        Section {
            LabeledRow("Update", value: extras.extras.update ? "Installed · \(bytesText(extras.extras.updateBytes))" : "None")
            LabeledRow("DLC", value: extras.extras.dlc ? L("Installed") + " · " + bytesText(extras.extras.dlcBytes) : L("None"))
            Button {
                extras.pick(.update)
            } label: {
                Label("Install update or DLC (.cia)", systemImage: "arrow.down.app")
            }
            if extras.extras.update {
                Button("Remove update", role: .destructive) { extras.confirmRemove = false }
            }
            if extras.extras.dlc {
                Button("Remove DLC", role: .destructive) { extras.confirmRemove = true }
            }
        } header: {
            Text("Updates & DLC")
        } footer: {
            Text("Pick the update or DLC as a .cia (or .zcia): encrypted ones work too once your keys are added. They apply to the game whether it is installed or a cartridge dump (.3ds, .cci).")
        }

        Section {
            Button {
                extras.pick(.save)
            } label: {
                Label("Import save (zip or folder)", systemImage: "square.and.arrow.down")
            }
            Button {
                let (url, problem) = N3DSSaves.exportSave(app)
                if let url { extras.exported = url } else { extras.message = problem }
            } label: {
                Label("Export save", systemImage: "square.and.arrow.up")
            }
        } header: {
            Text("Save data")
        } footer: {
            Text("Import takes a save from Checkpoint, JKSM or another emulator: the folder with the save's files (or a zip of it). The current save is backed up to Files › Hinoki › Save Backups first. Close the game before importing.")
        }

        Section {
            NavigationLink {
                N3DSCheatsView(app: app)
                    .onDisappear { extras.load() }
            } label: {
                LabeledRow {
                    Text(extras.cheatCount == 0 ? "None" : "\(extras.cheatCount)")
                } label: {
                    Label("Cheats", systemImage: "wand.and.stars")
                }
            }
        } footer: {
            Text("Action Replay / Gateway codes. Turned-on cheats apply the next time the game starts.")
        }

        Section {
            LabeledRow("Installed", value: extras.modSummary.isEmpty ? "None" : extras.modSummary)
            NavigationLink {
                ModCatalogView(titleId: app.titleId, game: app)
                    .onDisappear { extras.load() }
            } label: {
                Label("Find mods in the library", systemImage: "sparkles")
            }
            Button {
                extras.pick(.mod)
            } label: {
                Label("Add a mod (zip, folder or .ips)", systemImage: "shippingbox")
            }
            if extras.hasModBackup {
                Button("Restore previous file mods") { extras.restoreFileMods() }
            }
            if !extras.modSummary.isEmpty || extras.hasModBackup {
                Button("Remove mods", role: .destructive) { extras.removeMods() }
            }
        } header: {
            Text("Mods")
        } footer: {
            Text("A mod's folder with romfs/ and/or exefs/ inside (or code.ips / code.bps), as Luma uses: luma/titles/\(app.titleId)/… works as is. Pick the zip, tick the folder, or open it and tap \"Use this folder\". Several mods are merged; files from the last one added win. They load the next time the game starts.")
        }
    }
}

// MARK: - Cheats

struct N3DSCheat: Identifiable, Equatable {
    var id = UUID()
    var name: String
    var enabled: Bool
    var notes: String
    var code: String
}

/// azahar/cheats/<title ID>.txt: "[Name]", "*citra_enabled", "*notes", then the code lines
enum N3DSCheatFile {
    static func url(_ titleId: String) -> URL? {
        n3dsUserFolder?.appendingPathComponent("cheats/\(titleId.uppercased()).txt")
    }

    static func load(_ titleId: String) -> [N3DSCheat] {
        guard let url = url(titleId), let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parse(text)
    }

    static func parse(_ text: String) -> [N3DSCheat] {
        var cheats: [N3DSCheat] = []
        var current: N3DSCheat?
        for raw in text.components(separatedBy: .newlines) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.count >= 2, line.hasPrefix("["), line.hasSuffix("]") {
                if let current, !current.code.isEmpty { cheats.append(current) }
                current = N3DSCheat(name: String(line.dropFirst().dropLast()), enabled: false, notes: "", code: "")
            } else if line.hasPrefix("*") {
                if line == "*citra_enabled" {
                    current?.enabled = true
                } else if let notes = current?.notes {
                    current?.notes = notes + (notes.isEmpty ? "" : "\n") + String(line.dropFirst())
                }
            } else if !line.isEmpty, let code = current?.code {
                current?.code = code + (code.isEmpty ? "" : "\n") + line
            }
        }
        if let current, !current.code.isEmpty { cheats.append(current) }
        return cheats
    }

    static func text(_ cheats: [N3DSCheat]) -> String {
        cheats.map { cheat in
            var block = "[\(cheat.name.replacingOccurrences(of: "]", with: ")"))]\n"
            if cheat.enabled { block += "*citra_enabled\n" }
            for note in cheat.notes.components(separatedBy: .newlines) where !note.isEmpty { block += "*\(note)\n" }
            block += cheat.code.uppercased() + "\n"
            return block
        }.joined(separator: "\n")
    }

    static func save(_ cheats: [N3DSCheat], for titleId: String) {
        guard let url = url(titleId) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if cheats.isEmpty {
            try? FileManager.default.removeItem(at: url)
        } else {
            try? text(cheats).write(to: url, atomically: true, encoding: .utf8)
        }
    }

    /// A code line: two groups of 8 hex digits
    static func validCode(_ code: String) -> Bool {
        let lines = code.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        guard !lines.isEmpty else { return false }
        return lines.allSatisfy { $0.range(of: "^[0-9A-Fa-f]{8} [0-9A-Fa-f]{8}$", options: .regularExpression) != nil }
    }
}

struct N3DSCheatsView: View {
    let app: GameApp
    @State private var cheats: [N3DSCheat] = []
    @State private var editing: N3DSCheat?
    @State private var importing = false
    @State private var message: String?

    var body: some View {
        Form {
            if cheats.isEmpty {
                Section {
                    Text("No cheats yet. Add one with its code, or import a .txt cheat file (Azahar / Citra format).")
                        .foregroundStyle(.secondary)
                }
            } else {
                Section {
                    ForEach($cheats) { $cheat in
                        Toggle(isOn: $cheat.enabled) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(cheat.name)
                                if !cheat.notes.isEmpty { Text(cheat.notes).font(.caption).foregroundStyle(.secondary).lineLimit(2) }
                            }
                        }
                        .contextMenu {
                            Button("Edit") { editing = cheat }
                            Button("Delete", role: .destructive) { cheats.removeAll { $0.id == cheat.id } }
                        }
                    }
                    .onDelete { cheats.remove(atOffsets: $0) }
                } footer: {
                    Text("Touch and hold a cheat to edit it. Changes apply the next time the game starts.")
                }
            }
            Section {
                Button {
                    editing = N3DSCheat(name: "", enabled: true, notes: "", code: "")
                } label: {
                    Label("Add a cheat", systemImage: "plus.circle.fill")
                }
                Button {
                    importing = true
                } label: {
                    Label("Import a cheat file (.txt)", systemImage: "doc.badge.plus")
                }
            }
        }
        .navigationTitle("Cheats")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { cheats = N3DSCheatFile.load(app.titleId) }
        .onValueChange(of: cheats) { _, updated in N3DSCheatFile.save(updated, for: app.titleId) }
        .sheet(item: $editing) { cheat in
            N3DSCheatEditor(cheat: cheat) { saved in
                if let index = cheats.firstIndex(where: { $0.id == saved.id }) {
                    cheats[index] = saved
                } else {
                    cheats.append(saved)
                }
            }
        }
        .hinokiImporter(isPresented: $importing, types: [.plainText, .text, .item], purpose: .cheat) { urls in
            guard let url = urls.first else { return }
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            guard let text = (try? String(contentsOf: url, encoding: .utf8)) ?? (try? String(contentsOf: url, encoding: .isoLatin1)) else {
                message = "That file couldn't be read."
                return
            }
            let found = N3DSCheatFile.parse(text)
            if found.isEmpty {
                message = "No cheats were found in it: each needs a [Name] line followed by its code."
            } else {
                let known = Set(cheats.map(\.name))
                cheats += found.filter { !known.contains($0.name) }
                message = "\(found.count) cheat\(found.count == 1 ? "" : "s") imported. Turn on the ones you want."
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }
}

private struct N3DSCheatEditor: View {
    @State var cheat: N3DSCheat
    let onSave: (N3DSCheat) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatNavigationStack {
            Form {
                Section("Name") {
                    TextField("Infinite lives", text: $cheat.name)
                }
                Section {
                    TextEditor(text: $cheat.code)
                        .font(.body.monospaced())
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .frame(minHeight: 160)
                } header: {
                    Text("Code")
                } footer: {
                    Text(cheat.code.isEmpty || N3DSCheatFile.validCode(cheat.code)
                         ? "One line per code: two groups of 8 hex digits, such as D3000000 00000000."
                         : "Each line must be two groups of 8 hex digits, such as D3000000 00000000.")
                        .foregroundStyle(cheat.code.isEmpty || N3DSCheatFile.validCode(cheat.code) ? Color.secondary : Color.orange)
                }
                Section("Notes") {
                    if #available(iOS 16.0, *) {
                        TextField("Optional", text: $cheat.notes, axis: .vertical)
                    } else {
                        TextField("Optional", text: $cheat.notes)
                    }
                }
                Section {
                    Toggle("On", isOn: $cheat.enabled)
                }
            }
            .navigationTitle(cheat.name.isEmpty ? "New cheat" : cheat.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        cheat.code = cheat.code.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
                            .filter { !$0.isEmpty }.joined(separator: "\n")
                        onSave(cheat)
                        dismiss()
                    }
                    .disabled(cheat.name.trimmingCharacters(in: .whitespaces).isEmpty || !N3DSCheatFile.validCode(cheat.code))
                }
            }
        }
    }
}

// MARK: - Screen size

/// Settings › Nintendo 3DS › Screen size: how big each screen is drawn. Sideways it works in Hinoki's
/// layouts (big screen + small screen, side by side); upright in the standard upright layout, where
/// smaller screens leave more room for the controls.
struct N3DSScreenSizeView: View {
    @AppStorage("n3ds.bigScreenSize") private var big = 1.0
    @AppStorage("n3ds.smallScreenSize") private var small = 1.0
    @AppStorage("n3ds.portraitTopSize") private var portraitTop = 1.0
    @AppStorage("n3ds.portraitTouchSize") private var portraitTouch = 1.0

    var body: some View {
        Form {
            Section {
                N3DSSizeSlider(title: "Big screen", value: $big, range: 0.5...1)
                N3DSSizeSlider(title: "Small screen", value: $small, range: 0.5...1.6)
            } header: {
                Text("Sideways")
            } footer: {
                Text("Big screen: the large screen in Big screen + small screen, or both screens in the side by side layouts. Small screen: the one beside the controls (tap it to swap). Azahar's overlay layouts keep their own sizes.")
            }
            Section {
                N3DSSizeSlider(title: "Top screen", value: $portraitTop, range: 0.5...1)
                N3DSSizeSlider(title: "Touch screen", value: $portraitTouch, range: 0.5...1.25)
            } header: {
                Text("Upright")
            } footer: {
                Text("With Portrait layout set to Top screen full width. Smaller screens leave more room for the controls below; the touch screen can also grow to the full width.")
            }
            Section {
                Button("Back to the defaults", role: .destructive) {
                    big = 1
                    small = 1
                    portraitTop = 1
                    portraitTouch = 1
                }
            } footer: {
                Text("In a game, the menu's Screen size changes them while you watch.")
            }
        }
        .navigationTitle("Screen size")
    }
}

private struct N3DSSizeSlider: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>

    var body: some View {
        VStack(alignment: .leading) {
            Text(verbatim: L(title) + ": \(Int((value * 100).rounded()))%")
            Slider(value: $value, in: range, step: 0.05)
        }
    }
}

/// The in-game Screen size panel: two sliders for the way the phone is held, over the running game so
/// each change shows at once. Done (or a tap outside) closes it.
final class N3DSScreenSizePanel: UIView {
    private let changed: () -> Void
    private let closed: () -> Void
    private let card = UIVisualEffectView(effect: UIBlurEffect(style: .systemThickMaterialDark))
    private var rows: [(key: String, label: UILabel, title: String, slider: UISlider)] = []

    init(portrait: Bool, changed: @escaping () -> Void, closed: @escaping () -> Void) {
        self.changed = changed
        self.closed = closed
        super.init(frame: .zero)
        backgroundColor = UIColor.black.withAlphaComponent(0.001) // catches taps outside the card
        card.layer.cornerRadius = 18
        card.clipsToBounds = true
        addSubview(card)
        let specs: [(String, String, Float, Float)] = portrait
            ? [("n3ds.portraitTopSize", "Top screen", 0.5, 1), ("n3ds.portraitTouchSize", "Touch screen", 0.5, 1.25)]
            : [("n3ds.bigScreenSize", "Big screen", 0.5, 1), ("n3ds.smallScreenSize", "Small screen", 0.5, 1.6)]
        for (key, title, low, high) in specs {
            let label = UILabel()
            label.textColor = .white
            label.font = .systemFont(ofSize: 14, weight: .semibold)
            let slider = UISlider()
            slider.minimumValue = low
            slider.maximumValue = high
            slider.value = Float(UserDefaults.standard.object(forKey: key) as? Double ?? 1)
            slider.addTarget(self, action: #selector(slid(_:)), for: .valueChanged)
            card.contentView.addSubview(label)
            card.contentView.addSubview(slider)
            rows.append((key, label, title, slider))
        }
        let done = UIButton(type: .system)
        done.setTitle(L("Done"), for: .normal)
        done.titleLabel?.font = .systemFont(ofSize: 16, weight: .bold)
        done.tag = 1
        done.addTarget(self, action: #selector(close), for: .touchUpInside)
        let reset = UIButton(type: .system)
        reset.setTitle(L("Reset"), for: .normal)
        reset.tag = 2
        reset.addTarget(self, action: #selector(resetSizes), for: .touchUpInside)
        card.contentView.addSubview(done)
        card.contentView.addSubview(reset)
        refreshLabels()
    }

    required init?(coder: NSCoder) { fatalError() }

    override func layoutSubviews() {
        super.layoutSubviews()
        let width = min(bounds.width - 32, 380)
        let rowHeight: CGFloat = 58
        let height = CGFloat(rows.count) * rowHeight + 56
        // low on the screen, so the screens above stay in view
        card.frame = CGRect(x: (bounds.width - width) / 2, y: bounds.height - safeAreaInsets.bottom - height - 12, width: width, height: height)
        for (index, row) in rows.enumerated() {
            let y = 12 + CGFloat(index) * rowHeight
            row.label.frame = CGRect(x: 16, y: y, width: width - 32, height: 20)
            row.slider.frame = CGRect(x: 16, y: y + 22, width: width - 32, height: 30)
        }
        let buttonsY = 12 + CGFloat(rows.count) * rowHeight
        card.contentView.viewWithTag(2)?.frame = CGRect(x: 16, y: buttonsY, width: 90, height: 36)
        card.contentView.viewWithTag(1)?.frame = CGRect(x: width - 106, y: buttonsY, width: 90, height: 36)
    }

    private func refreshLabels() {
        for row in rows {
            row.label.text = L(row.title) + ": \(Int((row.slider.value * 100).rounded()))%"
        }
    }

    @objc private func slid(_ slider: UISlider) {
        // steps of 5%
        slider.value = (slider.value * 20).rounded() / 20
        guard let row = rows.first(where: { $0.slider === slider }) else { return }
        let value = Double(slider.value)
        if UserDefaults.standard.object(forKey: row.key) as? Double != value {
            UserDefaults.standard.set(value, forKey: row.key)
            changed()
        }
        refreshLabels()
    }

    @objc private func resetSizes() {
        for row in rows {
            row.slider.value = 1
            UserDefaults.standard.set(1.0, forKey: row.key)
        }
        refreshLabels()
        changed()
    }

    @objc private func close() {
        removeFromSuperview()
        closed()
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        // a tap outside the card closes it
        if let point = touches.first?.location(in: self), !card.frame.contains(point) { close() }
    }
}

// MARK: - xdelta patcher

/// Settings › Nintendo 3DS › Patch a game file: a patch (xdelta, IPS, UPS or BPS: fan translations,
/// restorations, "enhanced" mods) applied to the original file on the phone. The patched file lands in Hinoki's
/// folder (Files › Hinoki › Patched), from where it can go into the library or be shared.
struct XdeltaPatcherView: View {
    @ObservedObject var model: LibraryModel
    /// from the mod catalog: the patch already downloaded, and the SHA-256 the result should have
    var initialPatch: URL? = nil
    var expectedSHA256: String? = nil

    private struct Source: Equatable {
        let url: URL
        let name: String
        /// picked from Files (needs security-scoped access), not a library game
        let picked: Bool
    }

    @State private var original: Source?
    @State private var patch: URL?
    /// "xdelta", "IPS", "IPS32", "UPS" or "BPS"
    @State private var patchFormat: String?
    private struct LibraryFile: Hashable {
        let title: String
        let url: URL
    }

    @State private var libraryFiles: [LibraryFile] = []
    @State private var choosing: Choosing?
    @State private var builtInPicker: Choosing?
    @State private var running = false
    @State private var progress = 0.0
    @State private var cancel: UnsafeMutablePointer<Int32>?
    @State private var result: URL?
    @State private var resultHash = ""
    @State private var message: String?
    @AppStorage("v3k.builtInPicker") private var preferBuiltInPicker = false

    private enum Choosing: Identifiable {
        case original, patch
        var id: Self { self }
    }

    static var outputFolder: URL {
        let url = HinokiFilePicker.root.appendingPathComponent("Patched", isDirectory: true)
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    var body: some View {
        Form {
            Section {
                Menu {
                    Button {
                        pick(.original)
                    } label: {
                        Label("From Files…", systemImage: "folder")
                    }
                    if !libraryFiles.isEmpty {
                        Section("Your 3DS games") {
                            ForEach(libraryFiles, id: \.url) { game in
                                Button(game.title + " · " + game.url.lastPathComponent) {
                                    original = Source(url: game.url, name: game.url.lastPathComponent, picked: false)
                                    result = nil
                                }
                            }
                        }
                    }
                } label: {
                    row(title: "Original file", value: original?.name, symbol: "doc")
                }
                Button {
                    pick(.patch)
                } label: {
                    row(title: "Patch", value: patch.map { $0.lastPathComponent + (patchFormat.map { " · \($0)" } ?? "") }, symbol: "bandage")
                }
            } footer: {
                Text("A patch is made for one exact file: the same game, version and region, in the same form (a .cci and a .cia of the same game are different files). If the patch's page names a file or a checksum, start from that one. Compressed games (.zcci, .zcia) can't be patched: use the original dump.")
            }

            Section {
                if running {
                    VStack(alignment: .leading, spacing: 8) {
                        ProgressView(value: progress)
                        HStack {
                            Text(verbatim: L("Patching…") + " \(Int(progress * 100))%")
                                .font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel", role: .destructive) { cancel?.pointee = 1 }
                        }
                    }
                } else {
                    Button {
                        start()
                    } label: {
                        Label("Patch", systemImage: "wand.and.stars")
                    }
                    .disabled(original == nil || patch == nil)
                }
            }

            if let result {
                Section {
                    LabeledRow(result.lastPathComponent) {
                        Text(ByteCountFormatter.string(fromByteCount: fileSize(result), countStyle: .file))
                    }
                    if !resultHash.isEmpty {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("SHA-256").font(.caption).foregroundStyle(.secondary)
                            Text(verbatim: resultHash)
                                .font(.system(.caption, design: .monospaced))
                                .textSelection(.enabled)
                        }
                        if let expected = expectedSHA256?.lowercased(), !expected.isEmpty {
                            if expected == resultHash.lowercased() {
                                Label("Matches the checksum the patch's makers give", systemImage: "checkmark.seal.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Label("Doesn't match the checksum the patch's makers give: the original file was probably a different dump. Don't use it.", systemImage: "xmark.octagon.fill")
                                    .foregroundStyle(.red)
                            }
                        }
                        Text(verbatim: L("Exact size") + ": " + fileSize(result).formatted() + " " + L("bytes"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button {
                        model.enqueue([result])
                        self.result = nil
                        message = L("Adding the patched game to the library. It moves there from the Patched folder (no second copy).")
                    } label: {
                        Label("Add to the library", systemImage: "plus.square.on.square")
                    }
                    CompatShareLink(item: result) {
                        Label("Share or save to Files…", systemImage: "square.and.arrow.up")
                    }
                } header: {
                    Text("Patched")
                } footer: {
                    Text("Saved in Files › On My iPhone › Hinoki › Patched. If the patch's page lists a SHA-256 or size for the result, it should match (press and hold to copy). If the game is already in your library, adding this one replaces it there (saves are kept).")
                }
            }
        }
        .navigationTitle("Patch a game file")
        .onAppear {
            findLibraryFiles()
            if patch == nil, let initialPatch { use(initialPatch, for: .patch) }
        }
        .fileImporter(isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } }),
                      allowedContentTypes: [.item]) { picked in
            let target = choosing
            choosing = nil
            switch picked {
            case .success(let url): use(url, for: target)
            case .failure: builtInPicker = target
            }
        }
        .sheet(item: $builtInPicker) { target in
            HinokiFilePicker(purpose: target == .patch ? .xdelta : .xdeltaSource) { urls in
                if let url = urls.first { use(url, for: target) }
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) { message = nil }
        }
    }

    private func row(title: LocalizedStringKey, value: String?, symbol: String) -> some View {
        HStack {
            Label(title, systemImage: symbol)
            Spacer()
            Text(value ?? L("Choose…"))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
    }

    private func pick(_ target: Choosing) {
        if preferBuiltInPicker { builtInPicker = target } else { choosing = target }
    }

    private func use(_ url: URL, for target: Choosing?) {
        result = nil
        switch target {
        case .original: original = Source(url: url, name: url.lastPathComponent, picked: true)
        case .patch:
            patch = url
            // the kind of patch, from its first bytes (not its name)
            let access = url.startAccessingSecurityScopedResource()
            patchFormat = v3k_patch_format(url.path).map { String(cString: $0) }
            if access { url.stopAccessingSecurityScopedResource() }
            if patchFormat == nil {
                message = L("This isn't a patch Hinoki can read. It applies xdelta (.xdelta, .vcdiff), IPS, UPS and BPS patches.")
            }
        case nil: break
        }
    }

    /// 3DS games kept as plain files (not compressed, not installed), to patch without finding the dump again
    private func findLibraryFiles() {
        let patchable: Set<String> = ["3ds", "cci", "cia", "cxi", "3dsx"]
        libraryFiles = model.apps.filter { $0.category == "3ds" }.compactMap { app in
            guard let path = takeString(v3k_n3ds_game_path(app.titleId)) else { return nil }
            let url = URL(fileURLWithPath: path)
            guard patchable.contains(url.pathExtension.lowercased()), FileManager.default.fileExists(atPath: path) else { return nil }
            return LibraryFile(title: app.title, url: url)
        }
    }

    private func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
    }

    /// Where the patched file goes: "<original> (patched).<ext>", numbered if it's taken
    private func outputURL(for original: String) -> URL {
        let base = (original as NSString).deletingPathExtension
        let ext = (original as NSString).pathExtension
        let folder = Self.outputFolder
        var candidate = folder.appendingPathComponent("\(base) (patched)" + (ext.isEmpty ? "" : ".\(ext)"))
        var number = 2
        while FileManager.default.fileExists(atPath: candidate.path) {
            candidate = folder.appendingPathComponent("\(base) (patched \(number))" + (ext.isEmpty ? "" : ".\(ext)"))
            number += 1
        }
        return candidate
    }

    /// The file's 3DS format from its first bytes, and the file renamed to match when its extension doesn't
    private static func namedForContents(_ url: URL) -> URL {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return url }
        let head = (try? handle.read(upToCount: 0x104)) ?? Data()
        try? handle.close()
        guard head.count >= 4 else { return url }
        let bytes = [UInt8](head)
        let magic = { (offset: Int) -> String in
            offset + 4 <= bytes.count ? String(bytes: bytes[offset..<offset + 4], encoding: .ascii) ?? "" : ""
        }
        let kind: String?
        if magic(0) == "3DSX" {
            kind = "3dsx"
        } else if magic(0x100) == "NCSD" {
            kind = ["cci", "3ds"].contains(url.pathExtension.lowercased()) ? nil : "cci"
        } else if magic(0x100) == "NCCH" {
            kind = "cxi"
        } else if bytes[0] == 0x20, bytes[1] == 0x20, bytes[2] == 0, bytes[3] == 0 {
            kind = "cia" // CIA header size, 0x2020
        } else {
            kind = nil
        }
        guard let kind, kind != url.pathExtension.lowercased() else { return url }
        var renamed = url.deletingPathExtension().appendingPathExtension(kind)
        var number = 2
        let stem = url.deletingPathExtension().lastPathComponent
        while FileManager.default.fileExists(atPath: renamed.path) {
            renamed = url.deletingLastPathComponent().appendingPathComponent("\(stem) \(number).\(kind)")
            number += 1
        }
        return (try? FileManager.default.moveItem(at: url, to: renamed)) != nil ? renamed : url
    }

    /// SHA-256 of the patched file, to compare with the one a patch's page gives
    private static func sha256(_ url: URL) -> String {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return "" }
        defer { try? handle.close() }
        var hasher = SHA256()
        while let chunk = try? handle.read(upToCount: 4 << 20), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private final class Progress {
        let report: (Double) -> Void
        init(report: @escaping (Double) -> Void) { self.report = report }
    }

    private func start() {
        guard let original, let patch, !running else { return }
        let output = outputURL(for: original.name)
        let flag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        flag.pointee = 0
        cancel = flag
        running = true
        progress = 0
        result = nil
        let box = Progress { value in
            DispatchQueue.main.async { progress = value }
        }
        DispatchQueue.global(qos: .userInitiated).async {
            let sourceAccess = original.picked && original.url.startAccessingSecurityScopedResource()
            let patchAccess = patch.startAccessingSecurityScopedResource()
            defer {
                if sourceAccess { original.url.stopAccessingSecurityScopedResource() }
                if patchAccess { patch.stopAccessingSecurityScopedResource() }
            }
            var error: UnsafeMutablePointer<CChar>?
            let context = Unmanaged.passRetained(box).toOpaque()
            let status = v3k_patch_apply(original.url.path, patch.path, output.path, { context, done, total in
                guard let context, total > 0 else { return }
                Unmanaged<Progress>.fromOpaque(context).takeUnretainedValue().report(Double(done) / Double(total))
            }, context, flag, &error)
            Unmanaged<Progress>.fromOpaque(context).release()
            let text = takeString(error)
            // A patch can turn one kind of file into another (a .cci in, a .cia out): the name follows
            // what came out, so the library imports it as what it is
            var final = output
            var digest = ""
            if status == 0 {
                final = Self.namedForContents(output)
                digest = Self.sha256(final)
            }
            DispatchQueue.main.async {
                running = false
                cancel = nil
                flag.deallocate()
                if status == 0 {
                    result = final
                    resultHash = digest
                    UINotificationFeedbackGenerator().notificationOccurred(.success)
                } else if text != "Cancelled." {
                    message = text ?? L("The patch couldn't be applied.")
                }
            }
        }
    }
}
