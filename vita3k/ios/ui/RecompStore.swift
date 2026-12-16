// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UniformTypeIdentifiers

/// Recomp store: PS Vita ports, the homebrew that runs a game's own code on a modded Vita (Android .so
/// loader ports, engine and decompilation ports). The list is dist/recomp-store.json (editable without a
/// new build). Hinoki installs a port's .vpk from its project's latest GitHub release, like on a Vita; the
/// player brings their own game files, which Hinoki puts in the port's data folder (ux0:data/...).
/// Hinoki never provides game files.
struct RecompProject: Codable, Identifiable, Hashable {
    struct ApkRule: Codable, Hashable {
        /// a file or a folder (ending in /) inside the .apk
        let from: String
        /// a folder inside the data folder ("" for the data folder itself)
        let to: String
    }

    let id: String
    let name: String
    let game: String
    let original: String?
    let kind: String
    let repo: String
    let summary: String
    let requires: String
    let asset: String
    let data: String
    let apk: [ApkRule]?
    let steps: [String]?
    /// zips from the same release the port also needs (its own data, never the game's), extracted into
    /// a Vita folder ("ux0:" for the memory card's root, as the port's instructions say)
    let extras: [Extra]?
    /// a file (path inside the data folder) that's only there once the player's game files are
    let check: String?
    /// needs no game files (open games, freeware, shareware data included)
    let free: Bool?
    /// picture, relative to the list's folder (dist/)
    let icon: String?
    /// the .vpk's title ID, to tell that it's installed
    let titleId: String?
    /// how big the player's game files are
    let size: String?
    let author: String?
    /// how often the port was downloaded (for sorting by popularity)
    let downloads: Int?
    /// the .vpk's address as the list last saw it, and its version: used when GitHub can't be asked
    let vpk: String?
    let version: String?

    var subtitle: String {
        [kind, original].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
    }

    var needsGameFiles: Bool { free != true }

    /// Draws with vitaGL: needs the Vita's shader compiler (libshacccg.suprx), which players add themselves
    var needsShaderCompiler: Bool {
        "\(requires) \(summary)".range(of: "libshacccg", options: .caseInsensitive) != nil
    }

    static var shaderCompilerInstalled: Bool {
        FileManager.default.fileExists(atPath: URL(fileURLWithPath: VitaFirmware.root).appendingPathComponent("ur0/data/libshacccg.suprx").path)
    }

    var iconURL: URL? {
        guard let icon, !icon.isEmpty else { return nil }
        return URL(string: icon, relativeTo: RecompStore.base)
    }

    var isInstalled: Bool {
        guard let titleId, !titleId.isEmpty, !titleId.contains("/"), !titleId.contains("..") else { return false }
        return FileManager.default.fileExists(atPath: URL(fileURLWithPath: VitaFirmware.root).appendingPathComponent("ux0/app/\(titleId)/eboot.bin").path)
    }

    struct Extra: Codable, Hashable {
        let asset: String
        let to: String
    }

    /// A Vita path ("ux0:", "ux0:data/x") in Hinoki's PS Vita storage
    static func folder(for vitaPath: String) -> URL? {
        guard let colon = vitaPath.firstIndex(of: ":") else { return nil }
        let device = vitaPath[..<colon]
        let path = vitaPath[vitaPath.index(after: colon)...].trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard !device.isEmpty, !device.contains("/"), !path.contains("..") else { return nil }
        let root = URL(fileURLWithPath: VitaFirmware.root).appendingPathComponent(String(device), isDirectory: true)
        return path.isEmpty ? root : root.appendingPathComponent(path, isDirectory: true)
    }

    /// The data folder in Hinoki's PS Vita storage ("ux0:data/x" -> <Vita folder>/ux0/data/x)
    var dataFolder: URL? {
        guard let folder = Self.folder(for: data), folder.pathComponents.count > URL(fileURLWithPath: VitaFirmware.root).pathComponents.count + 1 else { return nil }
        return folder
    }

    /// The player's game files are in the data folder: the check file if the port names one (any letter
    /// case, as PC copies vary), otherwise anything at all
    var hasData: Bool {
        guard let folder = dataFolder else { return false }
        let manager = FileManager.default
        guard let check, !check.isEmpty else {
            guard let items = try? manager.contentsOfDirectory(atPath: folder.path) else { return false }
            return items.contains { !$0.hasPrefix(".") }
        }
        var current = folder
        for part in check.split(separator: "/") {
            guard let items = try? manager.contentsOfDirectory(atPath: current.path),
                  let match = items.first(where: { $0.caseInsensitiveCompare(String(part)) == .orderedSame }) else { return false }
            current = current.appendingPathComponent(match)
        }
        return true
    }
}

private struct RecompCatalog: Codable {
    let projects: [RecompProject]
    let credits: String?
}

struct RecompRelease {
    let version: String
    let vpk: URL?
    let page: URL
    /// the extras found in the release, and where each goes
    let extras: [(url: URL, to: String)]
}

@MainActor
final class RecompStore: ObservableObject {
    @Published var projects: [RecompProject] = []
    @Published var loading = false
    @Published var failure: String?

    nonisolated static let base = URL(string: "https://raw.githubusercontent.com/oledz-i/Hinoki/main/dist/")!
    nonisolated static let source = URL(string: "recomp-store.json", relativeTo: base)!.absoluteURL
    @Published var credits: String?
    private static var cacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("recomp-store-v4.json")
    }

    func load() async {
        if projects.isEmpty, let data = try? Data(contentsOf: Self.cacheFile),
           let catalog = try? JSONDecoder().decode(RecompCatalog.self, from: data) {
            projects = catalog.projects
            credits = catalog.credits
        }
        loading = true
        defer { loading = false }
        do {
            var request = URLRequest(url: Self.source)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 15
            let (data, _) = try await URLSession.shared.data(for: request)
            let catalog = try JSONDecoder().decode(RecompCatalog.self, from: data)
            projects = catalog.projects
            credits = catalog.credits
            failure = nil
            try? data.write(to: Self.cacheFile, options: .atomic)
        } catch {
            if projects.isEmpty { failure = error.localizedDescription }
        }
    }

    /// Releases already looked up this session (GitHub allows 60 lookups an hour without an account)
    private static var releases: [String: (release: RecompRelease, at: Date)] = [:]

    /// The project's latest release, and in it the .vpk matching its pattern
    static func latestRelease(of project: RecompProject) async throws -> RecompRelease {
        if let cached = releases[project.repo], Date().timeIntervalSince(cached.at) < 30 * 60 { return cached.release }
        let release = try await fetchRelease(of: project)
        releases[project.repo] = (release, Date())
        return release
    }

    private static func fetchRelease(of project: RecompProject) async throws -> RecompRelease {
        do {
            return try await lookUpRelease(of: project)
        } catch {
            // GitHub limiting lookups, or offline for its API: the .vpk the list knows still installs
            if let known = project.vpk.flatMap(URL.init(string:)),
               let page = URL(string: "https://github.com/\(project.repo)/releases") {
                return RecompRelease(version: project.version ?? "", vpk: known, page: page, extras: [])
            }
            throw error
        }
    }

    /// The newest release that has the port's .vpk: the latest one often has none (a source-only tag, a
    /// pre-release, an asset renamed), or the project has only pre-releases ("latest" then answers 404)
    private static func lookUpRelease(of project: RecompProject) async throws -> RecompRelease {
        struct Release: Decodable {
            struct Asset: Decodable {
                let name: String
                let browser_download_url: URL
            }
            let tag_name: String
            let html_url: URL
            let assets: [Asset]
            let draft: Bool?
            let prerelease: Bool?
        }
        // (the repo comes from the store's list: a malformed one is an error, not a crash)
        guard let url = URL(string: "https://api.github.com/repos/\(project.repo)/releases?per_page=15") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 15
        let (data, response) = try await URLSession.shared.data(for: request)
        if let http = response as? HTTPURLResponse {
            if http.statusCode == 404 {
                throw URLError(.fileDoesNotExist, userInfo: [NSLocalizedDescriptionKey: L("This project has no release yet.")])
            }
            if http.statusCode == 403 || http.statusCode == 429 {
                throw URLError(.resourceUnavailable, userInfo: [NSLocalizedDescriptionKey: L("GitHub is limiting lookups for now: try again in a few minutes.")])
            }
        }
        let releases = try JSONDecoder().decode([Release].self, from: data).filter { $0.draft != true }
        func first(in release: Release, matching expression: String, fallback suffix: String) -> URL? {
            let pattern = try? NSRegularExpression(pattern: expression)
            return release.assets.first { asset in
                if let pattern { return pattern.firstMatch(in: asset.name, range: NSRange(asset.name.startIndex..., in: asset.name)) != nil }
                return asset.name.lowercased().hasSuffix(suffix)
            }?.browser_download_url
        }
        // stable releases first, newest first (the API's order)
        let ordered = releases.filter { $0.prerelease != true } + releases.filter { $0.prerelease == true }
        guard let release = ordered.first(where: { first(in: $0, matching: project.asset, fallback: ".vpk") != nil }) ?? releases.first else {
            throw URLError(.fileDoesNotExist, userInfo: [NSLocalizedDescriptionKey: L("This project has no release yet.")])
        }
        let extras = (project.extras ?? []).compactMap { extra in first(in: release, matching: extra.asset, fallback: ".zip").map { (url: $0, to: extra.to) } }
        return RecompRelease(version: release.tag_name, vpk: first(in: release, matching: project.asset, fallback: ".vpk"), page: release.html_url, extras: extras)
    }

    /// Extracts one of the port's own zips into a Vita folder, merging with what's there
    nonisolated static func installExtra(_ zip: URL, to vitaPath: String) throws {
        guard let destination = RecompProject.folder(for: vitaPath) else { throw URLError(.badURL) }
        let manager = FileManager.default
        let work = manager.temporaryDirectory.appendingPathComponent("extra-" + UUID().uuidString)
        try manager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: work) }
        var message: UnsafeMutablePointer<CChar>?
        let ok = v3k_unzip(zip.path, work.path, &message)
        let text = message.map { String(cString: $0) } ?? ""
        if let message { v3k_free_string(message) }
        guard ok else { throw URLError(.cannotDecodeContentData, userInfo: [NSLocalizedDescriptionKey: text.isEmpty ? L("Installation failed.") : text]) }
        try merge(work, into: destination)
    }

    /// Copies a folder's contents into another, file by file (existing files are replaced, nothing else is removed)
    nonisolated private static func merge(_ source: URL, into destination: URL) throws {
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        for item in try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: [.isDirectoryKey]) {
            let name = item.lastPathComponent
            guard name != "__MACOSX", name != ".DS_Store" else { continue }
            let out = destination.appendingPathComponent(name)
            if (try? item.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                var isFolder: ObjCBool = false
                if manager.fileExists(atPath: out.path, isDirectory: &isFolder), !isFolder.boolValue { try manager.removeItem(at: out) }
                try merge(item, into: out)
            } else {
                try? manager.removeItem(at: out)
                try manager.moveItem(at: item, to: out)
            }
        }
    }

    /// Copies what the project needs from the player's .apk (a zip) into its data folder
    nonisolated static func importAPK(_ apk: URL, for project: RecompProject) throws -> Int {
        guard let destination = project.dataFolder, let rules = project.apk, !rules.isEmpty else { return 0 }
        let manager = FileManager.default
        let work = manager.temporaryDirectory.appendingPathComponent("apk-" + UUID().uuidString)
        try manager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: work) }
        var message: UnsafeMutablePointer<CChar>?
        let ok = v3k_unzip(apk.path, work.path, &message)
        let text = message.map { String(cString: $0) } ?? ""
        if let message { v3k_free_string(message) }
        guard ok else {
            throw URLError(.cannotDecodeContentData, userInfo: [NSLocalizedDescriptionKey: text.isEmpty ? L("The .apk could not be opened.") : text])
        }
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        var copied = 0
        for rule in rules {
            let source = work.appendingPathComponent(rule.from)
            let target = rule.to.isEmpty ? destination : destination.appendingPathComponent(rule.to)
            try manager.createDirectory(at: target, withIntermediateDirectories: true)
            var isFolder: ObjCBool = false
            guard manager.fileExists(atPath: source.path, isDirectory: &isFolder) else { continue }
            let items = isFolder.boolValue ? (try manager.contentsOfDirectory(at: source, includingPropertiesForKeys: nil)) : [source]
            for item in items {
                let out = target.appendingPathComponent(item.lastPathComponent)
                try? manager.removeItem(at: out)
                try manager.copyItem(at: item, to: out)
                copied += 1
            }
        }
        if copied == 0 {
            throw URLError(.fileDoesNotExist, userInfo: [NSLocalizedDescriptionKey: L("None of the files this port needs are in this .apk: check its version on the project page.")])
        }
        return copied
    }

    /// Extracts a zip the player picked (a zipped game folder, an .obb, an .apk) into the data folder
    nonisolated static func unzipIntoData(_ zip: URL, for project: RecompProject) throws {
        let scoped = zip.startAccessingSecurityScopedResource()
        defer { if scoped { zip.stopAccessingSecurityScopedResource() } }
        try installExtra(zip, to: project.data)
    }

    /// Copies files or folders the player picked into the project's data folder
    nonisolated static func addFiles(_ urls: [URL], for project: RecompProject) throws -> Int {
        guard let destination = project.dataFolder else { return 0 }
        let manager = FileManager.default
        try manager.createDirectory(at: destination, withIntermediateDirectories: true)
        var copied = 0
        for url in urls {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let out = destination.appendingPathComponent(url.lastPathComponent)
            var isFolder: ObjCBool = false
            if manager.fileExists(atPath: url.path, isDirectory: &isFolder), isFolder.boolValue,
               manager.fileExists(atPath: out.path) {
                // a folder that's already there (the port's own files, or an earlier copy): merge into it
                let staging = manager.temporaryDirectory.appendingPathComponent("add-" + UUID().uuidString)
                try manager.copyItem(at: url, to: staging)
                defer { try? manager.removeItem(at: staging) }
                try merge(staging, into: out)
            } else {
                try? manager.removeItem(at: out)
                try manager.copyItem(at: url, to: out)
            }
            copied += 1
        }
        return copied
    }
}

struct RecompStoreView: View {
    enum Filter: String, CaseIterable, Identifiable {
        case all, android, decomp, native
        var id: String { rawValue }
        var title: String {
            switch self {
            case .all: L("All")
            case .android: L("Android")
            case .decomp: L("Decomps")
            case .native: L("Native")
            }
        }
        func matches(_ project: RecompProject) -> Bool {
            let kind = project.kind.lowercased()
            switch self {
            case .all: return true
            case .android: return kind.contains("android")
            case .decomp: return kind.contains("decomp")
            case .native: return !kind.contains("android") && !kind.contains("decomp")
            }
        }
    }

    @StateObject private var store = RecompStore()
    @State private var search = ""
    @State private var filter: Filter = .all
    @State private var popular = true
    /// title IDs installed, read once per appearance (not per row)
    @State private var installed: Set<String> = []

    private var shown: [RecompProject] {
        let words = search.lowercased().split(separator: " ")
        let matching = store.projects.filter { project in
            guard filter.matches(project) else { return false }
            guard !words.isEmpty else { return true }
            let text = "\(project.name) \(project.game) \(project.author ?? "") \(project.repo) \(project.summary)".lowercased()
            return words.allSatisfy { text.contains($0) }
        }
        guard popular else { return matching.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending } }
        return matching.sorted { ($0.downloads ?? 0, $1.name) > ($1.downloads ?? 0, $0.name) }
    }

    var body: some View {
        List {
            Section {
                Picker(L("Kind"), selection: $filter) {
                    ForEach(Filter.allCases) { (option: Filter) in Text(option.title).tag(option) }
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
            } footer: {
                Text(L("PS Vita ports that run a game's own code, installed like on a modded Vita. Most need your own copy of the game: Hinoki doesn't provide game files."))
            }
            if let failure = store.failure {
                Section {
                    Text(failure).foregroundStyle(.secondary)
                    Button(L("Try again")) { Task { await store.load() } }
                }
            }
            Section {
                ForEach(shown) { (project: RecompProject) in
                    NavigationLink {
                        RecompProjectView(project: project)
                    } label: {
                        RecompRow(project: project, installed: project.titleId.map(installed.contains) ?? false)
                    }
                }
            } footer: {
                if let credits = store.credits { Text(credits) }
            }
        }
        .overlay {
            if store.loading && store.projects.isEmpty { ProgressView() }
        }
        .searchable(text: $search, prompt: L("Search ports"))
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    Picker(L("Sort"), selection: $popular) {
                        Text(L("Popular")).tag(true)
                        Text(L("A to Z")).tag(false)
                    }
                } label: { Image(systemName: "arrow.up.arrow.down") }
            }
        }
        .navigationTitle(L("Recomp store"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load() }
        .task {
            URLCache.growForPictures()
            await store.load()
        }
        .onAppear { installed = Self.installedTitles() }
    }

    private static func installedTitles() -> Set<String> {
        let apps = URL(fileURLWithPath: VitaFirmware.root).appendingPathComponent("ux0/app")
        return Set((try? FileManager.default.contentsOfDirectory(atPath: apps.path)) ?? [])
    }
}

private struct RecompIcon: View {
    let url: URL?
    var size: CGFloat = 44

    var body: some View {
        AsyncImage(url: url) { (phase: AsyncImagePhase) in
            if let image = phase.image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "shippingbox.fill").font(.system(size: size * 0.4)).foregroundStyle(.secondary)
            }
        }
        .frame(width: size, height: size)
        .background(Color.secondary.opacity(0.12))
        .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
    }
}

private struct RecompRow: View {
    let project: RecompProject
    let installed: Bool

    var body: some View {
        HStack(spacing: 12) {
            RecompIcon(url: project.iconURL)
            VStack(alignment: .leading, spacing: 2) {
                Text(project.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(project.subtitle).font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if installed {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).accessibilityLabel(L("Installed"))
            } else if project.free == true {
                Text(L("No game needed")).font(.caption2.weight(.semibold)).padding(.horizontal, 7).padding(.vertical, 3)
                    .background(Color.accentColor.opacity(0.15), in: Capsule())
            }
        }
        .padding(.vertical, 2)
    }
}

private struct RecompProjectView: View {
    let project: RecompProject
    @EnvironmentObject private var model: LibraryModel
    @Environment(\.openURL) private var openURL
    @State private var release: RecompRelease?
    @State private var failure: String?
    @State private var confirmed = false
    @State private var working: String?
    @State private var message: String?
    @State private var picking = false
    /// what the importer is for
    @State private var pickMode: PickMode = .files
    @State private var hasData = false
    @State private var installed = false

    enum PickMode { case apk, files, zip }

    private var allowed: Bool { (confirmed || !project.needsGameFiles) && working == nil }

    var body: some View {
        List {
            header
            if project.needsGameFiles {
                Section(L("You need")) {
                    Label(project.requires, systemImage: "opticaldisc")
                    if let size = project.size { LabeledRow(L("Size"), value: size) }
                    if project.needsShaderCompiler && !RecompProject.shaderCompilerInstalled {
                        NavigationLink {
                            PluginsView()
                        } label: {
                            Label(L("Needs the PS Vita shader compiler (libshacccg.suprx): add it in Plugins."), systemImage: "exclamationmark.triangle.fill")
                                .foregroundStyle(.orange)
                        }
                    }
                    Toggle(L("I have my own copy of this game"), isOn: $confirmed)
                }
            }
            portSection
            if project.dataFolder != nil && (project.needsGameFiles || project.steps != nil) {
                filesSection
            } else if project.needsGameFiles {
                Section(L("2. Your game files")) {
                    Text(L("Where this port's game files go is on its project page.")).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            linksSection
        }
        .overlay {
            if let working {
                VStack(spacing: 10) { ProgressView(); Text(working).font(.footnote) }
                    .padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        // one importer for all (several on one view don't all work)
        .fileImporter(isPresented: $picking, allowedContentTypes: allowedTypes, allowsMultipleSelection: pickMode == .files) { result in
            let mode = pickMode
            guard case let .success(urls) = result, let first = urls.first else { return }
            switch mode {
            case .apk: Task { await importAPK(first) }
            case .zip: Task { await unzip(first) }
            case .files: Task { await addFiles(urls) }
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button(L("OK"), role: .cancel) {}
        }
        .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            hasData = project.hasData
            installed = project.isInstalled
            await fetch()
        }
    }

    private var allowedTypes: [UTType] {
        switch pickMode {
        case .apk: [UTType(filenameExtension: "apk") ?? .zip, .zip, .data]
        case .zip: [.zip, UTType(filenameExtension: "obb") ?? .data, UTType(filenameExtension: "apk") ?? .data, .data]
        case .files: [.item, .folder]
        }
    }

    private var header: some View {
        Section {
            HStack(alignment: .top, spacing: 14) {
                RecompIcon(url: project.iconURL, size: 64)
                VStack(alignment: .leading, spacing: 4) {
                    Text(project.name).font(.title3.weight(.bold))
                    Text(project.subtitle).font(.caption).foregroundStyle(.secondary)
                    if let author = project.author { Text(author).font(.caption).foregroundStyle(.secondary) }
                }
            }
            .padding(.vertical, 4)
            Text(project.summary).font(.subheadline)
        }
    }

    private var portSection: some View {
        Section(project.needsGameFiles ? L("1. The port") : L("The port")) {
            if let release {
                LabeledRow(L("Latest release"), value: release.version)
                if let vpk = release.vpk {
                    Button { Task { await install(vpk) } } label: {
                        Label(installed ? L("Reinstall or update the port") : L("Install the port"), systemImage: "arrow.down.circle.fill")
                    }
                    .disabled(!allowed)
                } else {
                    Text(L("This release has no .vpk: the project's page says how to get it.")).foregroundStyle(.secondary)
                }
            } else if let failure {
                Text(failure).foregroundStyle(.secondary)
                Button(L("Try again")) { Task { await fetch() } }
            } else {
                HStack { ProgressView(); Text(L("Looking for the latest release…")).foregroundStyle(.secondary) }
            }
            if installed {
                Label(L("Installed"), systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            }
        }
    }

    private var filesSection: some View {
        Section {
            if let steps = project.steps {
                ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                    Text("\(index + 1). \(step)").font(.subheadline)
                }
            }
            if project.apk?.isEmpty == false {
                Button { pick(.apk) } label: { Label(L("Choose your .apk"), systemImage: "doc.zipper") }
                    .disabled(!allowed)
            }
            Button { pick(.files) } label: { Label(L("Add files (.obb, data folders…)"), systemImage: "folder.badge.plus") }
                .disabled(!allowed)
            Button { pick(.zip) } label: { Label(L("Unzip an archive into it"), systemImage: "archivebox") }
                .disabled(!allowed)
            LabeledRow(L("Data folder"), value: project.data)
            if project.needsGameFiles {
                Label(hasData ? L("Game files are in place") : L("No game files yet"), systemImage: hasData ? "checkmark.circle.fill" : "circle.dashed")
                    .foregroundStyle(hasData ? .green : .secondary)
            }
        } header: {
            Text(project.needsGameFiles ? L("2. Your game files") : L("Files"))
        } footer: {
            Text(L("Unzipping puts what's inside the archive (a zipped game folder, an .obb) into the data folder."))
        }
    }

    private var linksSection: some View {
        Section {
            if let release { Button { openURL(release.page) } label: { Label(L("Release notes"), systemImage: "doc.text") } }
            if let page = URL(string: "https://github.com/\(project.repo)") {
                Button { openURL(page) } label: { Label(L("Project page"), systemImage: "globe") }
            }
        } footer: {
            Text(L("Ports are made for real PS Vitas: some need features Hinoki doesn't have yet, and may not start."))
        }
    }

    private func pick(_ mode: PickMode) {
        pickMode = mode
        picking = true
    }

    private func fetch() async {
        failure = nil
        do {
            release = try await RecompStore.latestRelease(of: project)
        } catch {
            failure = error.localizedDescription
        }
    }

    /// Downloads the .vpk and installs it like any other (it shows up with the games)
    private func install(_ vpk: URL) async {
        working = L("Downloading…")
        defer { working = nil }
        do {
            let (temporary, _) = try await URLSession.shared.download(from: vpk)
            let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".vpk")
            try FileManager.default.moveItem(at: temporary, to: file)
            working = L("Installing…")
            let (ok, text): (Bool, String) = await Task.detached(priority: .userInitiated) {
                var output: UnsafeMutablePointer<CChar>?
                let ok = v3k_install(file.path, "", nil, nil, &output)
                try? FileManager.default.removeItem(at: file)
                return (ok, takeString(output) ?? (ok ? L("Installed.") : L("Installation failed.")))
            }.value
            // then the port's own data from the same release
            if ok, let extras = release?.extras, !extras.isEmpty {
                working = L("Installing the port's data…")
                for extra in extras {
                    let (temporary, _) = try await URLSession.shared.download(from: extra.url)
                    let zip = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".zip")
                    try FileManager.default.moveItem(at: temporary, to: zip)
                    defer { try? FileManager.default.removeItem(at: zip) }
                    let to = extra.to
                    try await Task.detached(priority: .userInitiated) { try RecompStore.installExtra(zip, to: to) }.value
                }
            }
            message = text
            installed = project.isInstalled
            model.reload()
        } catch {
            message = error.localizedDescription
        }
    }

    private func importAPK(_ url: URL) async {
        working = L("Copying your game files…")
        defer { working = nil }
        let project = project
        let result: Result<Int, Error> = await Task.detached(priority: .userInitiated) {
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            return Result { try RecompStore.importAPK(url, for: project) }
        }.value
        switch result {
        case let .success(count): message = String(format: L("%lld items copied into %@."), count, project.data)
        case let .failure(error): message = error.localizedDescription
        }
        hasData = project.hasData
    }

    private func unzip(_ url: URL) async {
        working = L("Copying your game files…")
        defer { working = nil }
        let project = project
        let result: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            Result { try RecompStore.unzipIntoData(url, for: project) }
        }.value
        switch result {
        case .success: message = String(format: L("Unzipped into %@."), project.data)
        case let .failure(error): message = error.localizedDescription
        }
        hasData = project.hasData
    }

    private func addFiles(_ urls: [URL]) async {
        working = L("Copying your game files…")
        defer { working = nil }
        let project = project
        let result: Result<Int, Error> = await Task.detached(priority: .userInitiated) {
            Result { try RecompStore.addFiles(urls, for: project) }
        }.value
        switch result {
        case let .success(count): message = String(format: L("%lld items copied into %@."), count, project.data)
        case let .failure(error): message = error.localizedDescription
        }
        hasData = project.hasData
    }
}
