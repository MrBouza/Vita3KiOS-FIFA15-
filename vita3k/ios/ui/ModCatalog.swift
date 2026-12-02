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
    /// a page with its own instructions (the GitHub page otherwise)
    let page: String?
    /// false: no one-tap install (a patch for a prepared file, an archive Hinoki can't open); a link only
    let install: Bool?
    /// also take pre-releases (betas) as the newest version
    let prerelease: Bool?
    let notes: String?
    let tags: [String]?

    var installable: Bool { install != false && repo != nil && asset != nil }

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
    let tag: String
    let date: Date?
    let assetName: String?
    let assetURL: URL?
    let size: Int64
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

    private static let urls = [
        "https://raw.githubusercontent.com/oledz-i/Hinoki/main/dist/mods.json",
        // the same through a CDN, for networks that can't reach raw.githubusercontent.com
        "https://cdn.jsdelivr.net/gh/oledz-i/Hinoki@main/dist/mods.json",
    ]
    private static let installsKey = "v3k.modCatalog.installs"
    private var lastRefresh = Date.distantPast
    private var releaseChecked: [String: Date] = [:]

    private static var cacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("mods.json")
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
        guard let repo = mod.repo else { return }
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
        let pattern = mod.asset.flatMap { try? NSRegularExpression(pattern: $0, options: [.caseInsensitive]) }
        let asset = release.assets.first { asset in
            guard let pattern else { return false }
            return pattern.firstMatch(in: asset.name, range: NSRange(asset.name.startIndex..., in: asset.name)) != nil
        }
        let date = release.published_at.flatMap { ISO8601DateFormatter().date(from: $0) }
        releases[mod.id] = CatalogRelease(tag: release.tag_name, date: date, assetName: asset?.name,
                                          assetURL: asset?.browser_download_url, size: asset?.size ?? 0)
    }

    /// Downloads the mod's newest release and puts it on the game's Mods page. Returns what to tell the
    /// player.
    func install(_ mod: CatalogMod, for game: GameApp) async -> String {
        await checkRelease(mod)
        guard let release = releases[mod.id], let url = release.assetURL else {
            return L("The mod's download couldn't be found. Open its page to get it.")
        }
        progress[mod.id] = 0
        defer { progress[mod.id] = nil }
        let file: URL
        do {
            file = try await Downloader.download(url) { [weak self] value in
                Task { @MainActor in self?.progress[mod.id] = value }
            }
        } catch {
            return L("The download didn't finish:") + " " + error.localizedDescription
        }
        // named like the release's file, so the importers see a .zip
        let named = file.deletingLastPathComponent().appendingPathComponent(release.assetName ?? url.lastPathComponent)
        try? FileManager.default.removeItem(at: named)
        try? FileManager.default.moveItem(at: file, to: named)
        defer { try? FileManager.default.removeItem(at: named) }

        // (unpacking: the bar stays full meanwhile)
        progress[mod.id] = 1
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

    /// Forgets that the catalog installed a mod (after the game's mods were removed)
    func forget(_ mod: CatalogMod) {
        installs[mod.id] = nil
        if let data = try? JSONEncoder().encode(installs) {
            UserDefaults.standard.set(data, forKey: Self.installsKey)
        }
    }
}

/// A download to a temporary file with progress
private final class Downloader: NSObject, URLSessionDownloadDelegate {
    private let report: (Double) -> Void
    private var continuation: CheckedContinuation<URL, Error>?

    private init(report: @escaping (Double) -> Void) {
        self.report = report
    }

    static func download(_ url: URL, progress: @escaping (Double) -> Void) async throws -> URL {
        let delegate = Downloader(report: progress)
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        return try await withCheckedThrowingContinuation { continuation in
            delegate.continuation = continuation
            var request = URLRequest(url: url)
            request.setValue("Hinoki", forHTTPHeaderField: "User-Agent")
            session.downloadTask(with: request).resume()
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

    var body: some View {
        let game = catalog.game(for: mod, in: model.apps)
        let release = catalog.releases[mod.id]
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
                    if release.size > 0 {
                        LabeledContent("Download", value: ByteCountFormatter.string(fromByteCount: release.size, countStyle: .file))
                    }
                } else if mod.repo != nil {
                    HStack { ProgressView(); Text("Checking the newest version…").foregroundStyle(.secondary) }
                }
                if let installed = catalog.installs[mod.id] {
                    LabeledContent("Installed", value: installed.tag)
                }
            }

            Section {
                if let value = catalog.progress[mod.id] {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(value: value)
                        Text(verbatim: L("Downloading…") + " \(Int(value * 100))%").font(.footnote).foregroundStyle(.secondary)
                    }
                } else if mod.installable {
                    if let game {
                        Button {
                            Task { message = await catalog.install(mod, for: game) }
                        } label: {
                            Label(L(catalog.hasUpdate(mod) ? "Update" : (catalog.installs[mod.id] != nil ? "Install again" : "Install")),
                                  systemImage: "arrow.down.circle.fill")
                        }
                        .disabled(release?.assetURL == nil)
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
                if mod.installable, let game {
                    Text(verbatim: L("Installs onto the Mods page of") + " " + game.title + " (" + game.titleId + "). " + L("It loads the next time the game starts. To take it off, remove the mods there."))
                }
            }
        }
        .navigationTitle(mod.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await catalog.checkRelease(mod) }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) { message = nil }
        }
    }
}
