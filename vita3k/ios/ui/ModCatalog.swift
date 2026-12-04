// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// The mod catalog: a list of good mods for PS Vita and 3DS games (dist/mods.json in the repository,
// read from GitHub so it grows without an app update). Each mod's newest release comes from its own
// GitHub releases; mods for games in the library install with one tap onto the game's Mods page.

import SwiftUI

struct CatalogMod: Decodable, Identifiable, Hashable {
    let id: String
    /// "3ds" or "vita"
    let system: String
    let name: String
    let game: String
    let titleIds: [String]
    let author: String?
    let summary: String
    /// owner/name on GitHub: its releases give the newest version
    let repo: String?
    /// which file of a release to download (a regular expression on its name)
    let asset: String?
    /// one file per region: title ID → the pattern for that region's file (instead of asset)
    let assets: [String: String]?
    /// "mod" (the default: unpacked onto the game's Mods page) or "xdelta" (a patch for the game file:
    /// downloaded, then applied with the patcher)
    let kind: String?
    /// xdelta: the SHA-256 the patched file should have, and what the patch must be applied to
    let resultSHA256: String?
    let base: String?
    /// "patchfile" mods: Vita3K patch files (.txt) by the game version they're for ("1.03", or "*"
    /// for any), straight from a link (no releases)
    let patchFiles: [String: String]?
    /// a page with its own instructions (the GitHub page otherwise)
    let page: String?
    /// false: no one-tap install (a patch for a prepared file, an archive Hinoki can't open); a link only
    let install: Bool?
    /// also take pre-releases (betas) as the newest version
    let prerelease: Bool?
    let notes: String?
    let tags: [String]?

    /// a patch for the game file, applied with the patcher ("xdelta" also covers IPS, UPS and BPS)
    var isPatch: Bool { kind == "xdelta" || kind == "patch" }
    var isPatchFile: Bool { kind == "patchfile" }
    var installable: Bool {
        if isPatchFile { return install != false && patchFiles != nil }
        return install != false && repo != nil && (asset != nil || assets != nil)
    }

    /// The patch file for a game version ("01.03" and "1.03" are the same), or the one for any version
    func patchFile(for version: String?) -> URL? {
        guard let patchFiles else { return nil }
        let number = { (text: String) in Double(text.trimmingCharacters(in: .whitespaces)) }
        if let version, let wanted = number(version),
           let match = patchFiles.first(where: { $0.key != "*" && number($0.key) == wanted }) {
            return URL(string: match.value)
        }
        return patchFiles["*"].flatMap { URL(string: $0) }
    }

    /// The download pattern for one game (its region's file when there is one per region)
    func pattern(for titleId: String?) -> String? {
        if let assets {
            if let titleId, let match = assets.first(where: { $0.key.caseInsensitiveCompare(titleId) == .orderedSame }) {
                return match.value
            }
            return asset
        }
        return asset
    }

    var pageURL: URL? {
        if let page, let url = URL(string: page) { return url }
        return repo.flatMap { URL(string: "https://github.com/\($0)") }
    }

    var systemName: String { system == "3ds" ? "3DS" : "PS Vita" }
}

private struct CatalogFile: Decodable {
    let version: Int
    let mods: [CatalogMod]
}

/// A mod's newest release on GitHub, and the file to download from it
struct CatalogRelease: Codable, Equatable {
    struct File: Codable, Equatable {
        let name: String
        let url: URL
        let size: Int64
    }

    let tag: String
    let date: Date?
    let files: [File]

    /// The release's file matching a pattern
    func file(matching pattern: String?) -> File? {
        guard let pattern, let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        return files.first { regex.firstMatch(in: $0.name, range: NSRange($0.name.startIndex..., in: $0.name)) != nil }
    }
}

/// What the catalog installed, to show "Installed" and "Update"
struct CatalogInstall: Codable, Equatable {
    let tag: String
    let titleId: String
    let date: Date
}

@MainActor
final class ModCatalog: ObservableObject {
    static let shared = ModCatalog()

    @Published private(set) var mods: [CatalogMod] = []
    @Published private(set) var loading = false
    @Published private(set) var failed: String?
    @Published private(set) var releases: [String: CatalogRelease] = [:]
    @Published private(set) var installs: [String: CatalogInstall] = [:]
    /// mod id → download progress (0...1), while installing
    @Published private(set) var progress: [String: Double] = [:]

    private static var previewCatalogRef: String? {
        guard !Updater.isReleaseBuild,
              let sha = Bundle.main.object(forInfoDictionaryKey: "V3KCommitFull") as? String,
              sha.utf8.count == 40,
              sha.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
            return nil
        }
        return sha
    }

    private static var urls: [String] {
        let stable = [
            "https://raw.githubusercontent.com/oledz-i/Hinoki/main/dist/mods.json",
            "https://cdn.jsdelivr.net/gh/oledz-i/Hinoki@main/dist/mods.json",
        ]
        guard let sha = previewCatalogRef else { return stable }
        return [
            "https://raw.githubusercontent.com/oledz-i/Hinoki/\(sha)/dist/mods.json",
            "https://cdn.jsdelivr.net/gh/oledz-i/Hinoki@\(sha)/dist/mods.json",
        ] + stable
    }
    private static let installsKey = "v3k.modCatalog.installs"
    private var lastRefresh = Date.distantPast
    private var releaseChecked: [String: Date] = [:]

    private static var cacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent(previewCatalogRef == nil ? "mods.json" : "mods-preview.json")
    }

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.installsKey),
           let saved = try? JSONDecoder().decode([String: CatalogInstall].self, from: data) {
            installs = saved
        }
        if let data = try? Data(contentsOf: Self.cacheFile), let file = try? JSONDecoder().decode(CatalogFile.self, from: data) {
            mods = file.mods
        }
    }

    /// The list from GitHub (at most every 10 minutes unless forced); the last one read stays meanwhile
    func refresh(force: Bool = false) async {
        guard force || Date().timeIntervalSince(lastRefresh) > 600, !loading else { return }
        loading = true
        defer { loading = false }
        for address in Self.urls {
            guard let url = URL(string: address) else { continue }
            var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
            request.setValue("Hinoki", forHTTPHeaderField: "User-Agent")
            do {
                let (data, response) = try await URLSession.shared.data(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { continue }
                let file = try JSONDecoder().decode(CatalogFile.self, from: data)
                mods = file.mods
                failed = nil
                lastRefresh = Date()
                try? data.write(to: Self.cacheFile, options: .atomic)
                return
            } catch {
                continue
            }
        }
        if mods.isEmpty { failed = L("The mod catalog couldn't be loaded. Check your connection and try again.") }
    }

    /// Mods for one game, by its title ID
    func mods(for titleId: String) -> [CatalogMod] {
        mods.filter { mod in mod.titleIds.contains { $0.caseInsensitiveCompare(titleId) == .orderedSame } }
    }

    /// The game in the library a mod is for (the first of its regions found)
    func game(for mod: CatalogMod, in apps: [GameApp]) -> GameApp? {
        apps.first { app in
            (mod.system == "3ds") == (app.category == "3ds")
                && mod.titleIds.contains { $0.caseInsensitiveCompare(app.titleId) == .orderedSame }
        }
    }

    func hasUpdate(_ mod: CatalogMod) -> Bool {
        guard let installed = installs[mod.id], let release = releases[mod.id] else { return false }
        return installed.tag != release.tag
    }

    /// The newest release of a mod from GitHub (asked at most every 30 minutes per mod: GitHub allows
    /// 60 questions an hour without an account)
    func checkRelease(_ mod: CatalogMod) async {
        guard let repo = mod.repo, !mod.isPatchFile else { return }
        if let checked = releaseChecked[mod.id], Date().timeIntervalSince(checked) < 1800, releases[mod.id] != nil { return }
        releaseChecked[mod.id] = Date()
        let address = mod.prerelease == true
            ? "https://api.github.com/repos/\(repo)/releases?per_page=5"
            : "https://api.github.com/repos/\(repo)/releases/latest"
        guard let url = URL(string: address) else { return }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Hinoki", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else { return }
        struct Asset: Decodable {
            let name: String
            let browser_download_url: URL
            let size: Int64
        }
        struct Release: Decodable {
            let tag_name: String
            let published_at: String?
            let draft: Bool?
            let assets: [Asset]
        }
        let decoder = JSONDecoder()
        let release: Release?
        if mod.prerelease == true {
            release = (try? decoder.decode([Release].self, from: data))?.first { $0.draft != true }
        } else {
            release = try? decoder.decode(Release.self, from: data)
        }
        guard let release else { return }
        let date = release.published_at.flatMap { ISO8601DateFormatter().date(from: $0) }
        releases[mod.id] = CatalogRelease(tag: release.tag_name, date: date,
                                          files: release.assets.map { .init(name: $0.name, url: $0.browser_download_url, size: $0.size) })
    }

    /// Downloads a release file into a folder of Hinoki's (for patches, kept: the patcher uses them)
    func download(_ mod: CatalogMod, file: CatalogRelease.File, to folder: URL) async throws -> URL {
        progress[mod.id] = 0
        defer { progress[mod.id] = nil }
        let temp = try await FileDownloader.download(file.url) { [weak self] value in
            Task { @MainActor in self?.progress[mod.id] = value }
        }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let destination = folder.appendingPathComponent(file.name)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: temp, to: destination)
        return destination
    }

    /// An xdelta mod: the patch downloaded into Files › Hinoki › Patches (and remembered as installed
    /// once the patcher has used it)
    func fetchPatch(_ mod: CatalogMod, for titleId: String?) async -> (URL?, String?) {
        await checkRelease(mod)
        guard let release = releases[mod.id], let file = release.file(matching: mod.pattern(for: titleId)) else {
            return (nil, L("The mod's download couldn't be found. Open its page to get it."))
        }
        do {
            let folder = HinokiFilePicker.root.appendingPathComponent("Patches", isDirectory: true)
            let url = try await download(mod, file: file, to: folder)
            installs[mod.id] = CatalogInstall(tag: release.tag, titleId: titleId ?? "", date: Date())
            if let data = try? JSONEncoder().encode(installs) {
                UserDefaults.standard.set(data, forKey: Self.installsKey)
            }
            return (url, nil)
        } catch {
            return (nil, L("The download didn't finish:") + " " + error.localizedDescription)
        }
    }

    /// Downloads the mod's newest release and puts it on the game's Mods page. Returns what to tell the
    /// player.
    func install(_ mod: CatalogMod, for game: GameApp) async -> String {
        if mod.isPatchFile {
            return await installPatchFile(mod, for: game)
        }
        await checkRelease(mod)
        guard let release = releases[mod.id], let asset = release.file(matching: mod.pattern(for: game.titleId)) else {
            return L("The mod's download couldn't be found. Open its page to get it.")
        }
        // named like the release's file, so the importers see a .zip or .7z
        let named: URL
        do {
            named = try await download(mod, file: asset,
                                       to: FileManager.default.temporaryDirectory.appendingPathComponent("mod-\(UUID().uuidString)"))
        } catch {
            return L("The download didn't finish:") + " " + error.localizedDescription
        }
        defer { try? FileManager.default.removeItem(at: named.deletingLastPathComponent()) }
        progress[mod.id] = 1
        defer { progress[mod.id] = nil }

        // (unpacking: the bar stays full meanwhile)
        var message: String
        var ok: Bool
        if mod.system == "3ds" {
            message = N3DSExtrasModel(app: game).addMod(named)
            ok = message.hasPrefix("Mod added") || message.hasPrefix("Code patch added")
        } else {
            let path = named.path, titleId = game.titleId
            let outcome: (Bool, String) = await Task.detached {
                var text: UnsafeMutablePointer<CChar>?
                let done = v3k_import_mod(titleId, path, &text)
                return (done, takeString(text) ?? "")
            }.value
            ok = outcome.0
            message = outcome.1
        }
        if ok {
            installs[mod.id] = CatalogInstall(tag: release.tag, titleId: game.titleId, date: Date())
            if let data = try? JSONEncoder().encode(installs) {
                UserDefaults.standard.set(data, forKey: Self.installsKey)
            }
            v3k_log_ui("Mod catalog: installed \(mod.id) \(release.tag) for \(game.titleId)")
        }
        return message
    }

    /// A Vita3K patch file for the game's version, added to its patches (Game settings › Patches)
    private func installPatchFile(_ mod: CatalogMod, for game: GameApp) async -> String {
        guard let url = mod.patchFile(for: game.version) else {
            return L("This patch isn't made for your version of the game.") + " (" + game.version + ")"
        }
        let file: URL
        do {
            file = try await download(mod, file: .init(name: url.lastPathComponent, url: url, size: 0),
                                      to: FileManager.default.temporaryDirectory.appendingPathComponent("patch-\(UUID().uuidString)"))
        } catch {
            return L("The download didn't finish:") + " " + error.localizedDescription
        }
        defer { try? FileManager.default.removeItem(at: file.deletingLastPathComponent()) }
        let path = file.path, titleId = game.titleId
        let (ok, message): (Bool, String) = await Task.detached {
            var text: UnsafeMutablePointer<CChar>?
            let done = v3k_import_patch_file(titleId, path, &text)
            return (done, takeString(text) ?? "")
        }.value
        if ok {
            installs[mod.id] = CatalogInstall(tag: url.lastPathComponent, titleId: game.titleId, date: Date())
            if let data = try? JSONEncoder().encode(installs) {
                UserDefaults.standard.set(data, forKey: Self.installsKey)
            }
            v3k_log_ui("Mod catalog: added patch \(mod.id) (\(url.lastPathComponent)) for \(game.titleId)")
        }
        return message.isEmpty ? (ok ? L("Patch added. It applies the next time the game starts.") : L("The patch couldn't be added.")) : message
    }

    /// Forgets that the catalog installed a mod (after the game's mods were removed)
    func forget(_ mod: CatalogMod) {
        installs[mod.id] = nil
        if let data = try? JSONEncoder().encode(installs) {
            UserDefaults.standard.set(data, forKey: Self.installsKey)
        }
    }
}

/// A download to a temporary file with progress (mods, firmware). Cancelling the calling task stops it
final class FileDownloader: NSObject, URLSessionDownloadDelegate {
    private let report: (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?

    private init(report: @escaping (Double) -> Void) {
        self.report = report
    }

    static func download(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let delegate = FileDownloader(report: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                // (a session that's already cancelled can't make tasks)
                if Task.isCancelled { continuation.resume(throwing: CancellationError()); return }
                delegate.continuation = continuation
                var request = URLRequest(url: url)
                request.setValue("Hinoki", forHTTPHeaderField: "User-Agent")
                session.downloadTask(with: request).resume()
            }
        } onCancel: {
            session.invalidateAndCancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            report(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // the file is gone once this returns: kept under a name of our own
        let kept = FileManager.default.temporaryDirectory.appendingPathComponent("mod-\(UUID().uuidString)")
        do {
            if let status = (downloadTask.response as? HTTPURLResponse)?.statusCode, status != 200 {
                throw URLError(.badServerResponse)
            }
            try FileManager.default.moveItem(at: location, to: kept)
            continuation?.resume(returning: kept)
        } catch {
            continuation?.resume(throwing: error)
        }
        continuation = nil
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
            continuation = nil
        }
    }
}

// MARK: - Screens

/// Settings › Mod catalog (and a game's page, for that game only)
struct ModCatalogView: View {
    @EnvironmentObject var model: LibraryModel
    @ObservedObject private var catalog = ModCatalog.shared
    /// one game's mods only (its page)
    var titleId: String? = nil
    @State private var search = ""
    @State private var system = "all"

    private var shown: [CatalogMod] {
        var list = titleId.map { catalog.mods(for: $0) } ?? catalog.mods
        if system != "all" { list = list.filter { $0.system == system } }
        if !search.isEmpty {
            let text = search.lowercased()
            list = list.filter { ($0.name + " " + $0.game + " " + ($0.author ?? "") + " " + ($0.tags ?? []).joined(separator: " ")).lowercased().contains(text) }
        }
        return list
    }

    var body: some View {
        let mine = shown.filter { catalog.game(for: $0, in: model.apps) != nil }
        let others = shown.filter { catalog.game(for: $0, in: model.apps) == nil }
        List {
            if titleId == nil {
                Section {
                    Picker("System", selection: $system) {
                        Text("All").tag("all")
                        Text("PS Vita").tag("vita")
                        Text("3DS").tag("3ds")
                    }
                    .pickerStyle(.segmented)
                } footer: {
                    Text("Mods picked by Hinoki for PS Vita and 3DS games, always at their newest version. The ones for games you have install with one tap onto the game's Mods page; check that your copy's region matches.")
                }
            }
            if catalog.mods.isEmpty {
                Section {
                    if catalog.loading {
                        HStack { ProgressView(); Text("Loading the catalog…").foregroundStyle(.secondary) }
                    } else if let failed = catalog.failed {
                        Text(failed).foregroundStyle(.secondary)
                        Button("Try again") { Task { await catalog.refresh(force: true) } }
                    }
                }
            }
            if !mine.isEmpty {
                Section(L(titleId == nil ? "For your games" : "For this game")) {
                    ForEach(mine) { mod in link(mod) }
                }
            }
            if !others.isEmpty {
                Section(L(titleId == nil ? "More mods" : "For other versions of this game")) {
                    ForEach(others) { mod in link(mod) }
                }
            }
            if titleId != nil && shown.isEmpty && !catalog.mods.isEmpty {
                Section {
                    Text("No mods for this game in the catalog yet.").foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Mod catalog")
        .searchable(text: $search)
        .refreshable { await catalog.refresh(force: true) }
        .task {
            await catalog.refresh()
            // update badges for what the catalog installed
            for mod in catalog.mods where catalog.installs[mod.id] != nil {
                await catalog.checkRelease(mod)
            }
        }
    }

    private func link(_ mod: CatalogMod) -> some View {
        NavigationLink {
            ModDetailView(mod: mod).environmentObject(model)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(mod.name).font(.headline)
                    if catalog.hasUpdate(mod) {
                        badge(L("Update"), .orange)
                    } else if catalog.installs[mod.id] != nil {
                        badge(L("Installed"), .green)
                    }
                }
                Text(verbatim: mod.game + " · " + mod.systemName).font(.subheadline).foregroundStyle(.secondary)
                Text(mod.summary).font(.caption).foregroundStyle(.secondary).lineLimit(2)
            }
            .padding(.vertical, 2)
        }
    }

    private func badge(_ text: String, _ color: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.bold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.2)))
            .foregroundStyle(color)
    }
}

struct ModDetailView: View {
    @EnvironmentObject var model: LibraryModel
    @ObservedObject private var catalog = ModCatalog.shared
    let mod: CatalogMod
    @State private var message: String?
    /// xdelta: the downloaded patch, opening the patcher
    @State private var patch: URL?
    @State private var showPatcher = false

    var body: some View {
        let game = catalog.game(for: mod, in: model.apps)
        let release = catalog.releases[mod.id]
        let file = release?.file(matching: mod.pattern(for: game?.titleId))
        Form {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(mod.name).font(.title3.weight(.semibold))
                    Text(verbatim: mod.game + " · " + mod.systemName).foregroundStyle(.secondary)
                    if let author = mod.author {
                        Text(verbatim: L("By") + " " + author).font(.footnote).foregroundStyle(.secondary)
                    }
                }
                Text(mod.summary)
                if let base = mod.base {
                    Label {
                        Text(verbatim: L("Patches") + ": " + base)
                    } icon: {
                        Image(systemName: "doc.badge.gearshape")
                    }
                    .font(.footnote)
                }
                if let notes = mod.notes {
                    Text(notes).font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                if let release {
                    LabeledContent("Newest version", value: release.tag)
                    if let date = release.date {
                        LabeledContent("Released", value: date.formatted(date: .abbreviated, time: .omitted))
                    }
                    if let file, file.size > 0 {
                        LabeledContent("Download", value: ByteCountFormatter.string(fromByteCount: file.size, countStyle: .file))
                    }
                } else if mod.repo != nil && !mod.isPatchFile {
                    HStack { ProgressView(); Text("Checking the newest version…").foregroundStyle(.secondary) }
                }
                if mod.isPatchFile, let game {
                    LabeledContent("Your version", value: game.version)
                    if mod.patchFile(for: game.version) == nil {
                        Text("This patch isn't made for your version of the game.").foregroundStyle(.orange)
                    }
                }
                if let installed = catalog.installs[mod.id] {
                    LabeledContent(mod.isPatch ? "Downloaded" : "Installed", value: installed.tag)
                }
            }

            Section {
                if let value = catalog.progress[mod.id] {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: value)
                        Text(verbatim: L("Downloading…") + " \(Int(value * 100))%").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if mod.installable && mod.isPatch {
                    Button {
                        Task {
                            let (url, problem) = await catalog.fetchPatch(mod, for: game?.titleId)
                            if let url {
                                patch = url
                                showPatcher = true
                            } else {
                                message = problem
                            }
                        }
                    } label: {
                        Label("Get the patch and open the patcher", systemImage: "bandage.fill")
                    }
                    .disabled(release != nil && file == nil)
                } else if mod.installable {
                    if let game {
                        Button {
                            Task { message = await catalog.install(mod, for: game) }
                        } label: {
                            Label(L(catalog.hasUpdate(mod) ? "Update" : (catalog.installs[mod.id] != nil ? "Install again" : "Install")),
                                  systemImage: "arrow.down.circle.fill")
                        }
                        .disabled(release != nil && file == nil)
                    } else {
                        Text("You don't have this game (or this version of it) in your library.").foregroundStyle(.secondary)
                    }
                }
                if let page = mod.pageURL {
                    Link(destination: page) {
                        Label("Open the mod's page", systemImage: "safari")
                    }
                }
            } footer: {
                if mod.installable && mod.isPatch {
                    Text("The patch is saved in Files › Hinoki › Patches, and the patcher opens with it: choose the original file, and the result can go into your library.")
                } else if mod.installable && mod.isPatchFile, let game {
                    Text(verbatim: L("Added to the patches of") + " " + game.title + " (" + game.titleId + "): " + L("turn it off there (Game settings › Patches) if you don't want it."))
                } else if mod.installable, let game {
                    Text(verbatim: L("Installs onto the Mods page of") + " " + game.title + " (" + game.titleId + "). " + L("It loads the next time the game starts. To take it off, remove the mods there."))
                }
            }
        }
        .navigationTitle(mod.name)
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(isPresented: $showPatcher) {
            XdeltaPatcherView(model: model, initialPatch: patch, expectedSHA256: mod.resultSHA256)
        }
        .task { await catalog.checkRelease(mod) }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) { message = nil }
        }
    }
}
