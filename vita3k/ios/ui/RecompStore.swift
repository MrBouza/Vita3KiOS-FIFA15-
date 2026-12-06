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
    let original: String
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

    static let source = URL(string: "https://raw.githubusercontent.com/oledz-i/Hinoki/main/dist/recomp-store.json")!
    private static var cacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("recomp-store-v2.json")
    }

    func load() async {
        if projects.isEmpty, let data = try? Data(contentsOf: Self.cacheFile),
           let catalog = try? JSONDecoder().decode(RecompCatalog.self, from: data) {
            projects = catalog.projects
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
        struct Release: Decodable {
            struct Asset: Decodable {
                let name: String
                let browser_download_url: URL
            }
            let tag_name: String
            let html_url: URL
            let assets: [Asset]
        }
        var request = URLRequest(url: URL(string: "https://api.github.com/repos/\(project.repo)/releases/latest")!)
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
        let release = try JSONDecoder().decode(Release.self, from: data)
        func first(matching expression: String, fallback suffix: String) -> URL? {
            let pattern = try? NSRegularExpression(pattern: expression)
            return release.assets.first { asset in
                if let pattern { return pattern.firstMatch(in: asset.name, range: NSRange(asset.name.startIndex..., in: asset.name)) != nil }
                return asset.name.lowercased().hasSuffix(suffix)
            }?.browser_download_url
        }
        let extras = (project.extras ?? []).compactMap { extra in first(matching: extra.asset, fallback: ".zip").map { (url: $0, to: extra.to) } }
        return RecompRelease(version: release.tag_name, vpk: first(matching: project.asset, fallback: ".vpk"), page: release.html_url, extras: extras)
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
    @StateObject private var store = RecompStore()

    var body: some View {
        List {
            Section {
                Label(L("PS Vita ports that run a game's own code, installed like on a modded Vita. Each needs your own copy of its game: Hinoki doesn't provide game files."), systemImage: "exclamationmark.shield")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            if let failure = store.failure {
                Section {
                    Text(failure).foregroundStyle(.secondary)
                    Button(L("Try again")) { Task { await store.load() } }
                }
            }
            Section {
                ForEach(store.projects) { project in
                    NavigationLink {
                        RecompProjectView(project: project)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(project.name).font(.body.weight(.semibold))
                            Text("\(project.kind) · \(project.original)").font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }
        }
        .overlay {
            if store.loading && store.projects.isEmpty { ProgressView() }
        }
        .navigationTitle(L("Recomp store"))
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { await store.load() }
        .task { await store.load() }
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
    /// what the importer is for: the .apk (one file) or other files
    @State private var pickingAPK = false
    @State private var hasData = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(project.name).font(.title3.weight(.bold))
                    Text("\(project.kind) · \(project.original)").font(.caption).foregroundStyle(.secondary)
                    Text(project.summary).font(.subheadline).padding(.top, 4)
                }
                .padding(.vertical, 4)
            }
            Section(L("You need")) {
                Label(project.requires, systemImage: "opticaldisc")
                Toggle(L("I have my own copy of this game"), isOn: $confirmed)
            }
            Section(L("1. The port")) {
                if let release {
                    LabeledContent(L("Latest release"), value: release.version)
                    if let vpk = release.vpk {
                        Button { Task { await install(vpk) } } label: { Label(L("Install the port"), systemImage: "arrow.down.circle.fill") }
                            .disabled(!confirmed || working != nil)
                    } else {
                        Text(L("This release has no .vpk: the project's page says how to get it.")).foregroundStyle(.secondary)
                    }
                } else if let failure {
                    Text(failure).foregroundStyle(.secondary)
                    Button(L("Try again")) { Task { await fetch() } }
                } else {
                    HStack { ProgressView(); Text(L("Looking for the latest release…")).foregroundStyle(.secondary) }
                }
            }
            Section {
                if let steps = project.steps {
                    ForEach(Array(steps.enumerated()), id: \.offset) { index, step in
                        Text("\(index + 1). \(step)").font(.subheadline)
                    }
                }
                if project.apk?.isEmpty == false {
                    Button { pickingAPK = true; picking = true } label: { Label(L("Choose your .apk"), systemImage: "doc.zipper") }
                        .disabled(!confirmed || working != nil)
                }
                Button { pickingAPK = false; picking = true } label: { Label(L("Add files (.obb, data folders…)"), systemImage: "folder.badge.plus") }
                    .disabled(!confirmed || working != nil)
                LabeledContent(L("Data folder"), value: project.data)
                Label(hasData ? L("Game files are in place") : L("No game files yet"), systemImage: hasData ? "checkmark.circle.fill" : "circle.dashed")
                    .foregroundStyle(hasData ? .green : .secondary)
            } header: {
                Text(L("2. Your game files"))
            }
            Section {
                if let release { Button { openURL(release.page) } label: { Label(L("Release notes"), systemImage: "doc.text") } }
                if let page = URL(string: "https://github.com/\(project.repo)") {
                    Button { openURL(page) } label: { Label(L("Project page"), systemImage: "globe") }
                }
            } footer: {
                Text(L("Ports are made for real PS Vitas: some need features Hinoki doesn't have yet, and may not start."))
            }
        }
        .overlay {
            if let working {
                VStack(spacing: 10) { ProgressView(); Text(working).font(.footnote) }
                    .padding(20).background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14))
            }
        }
        // one importer for both (two on one view don't both work)
        .fileImporter(isPresented: $picking,
                      allowedContentTypes: pickingAPK ? [UTType(filenameExtension: "apk") ?? .zip, .zip, .data] : [.item, .folder],
                      allowsMultipleSelection: !pickingAPK) { result in
            let apk = pickingAPK
            guard case let .success(urls) = result, !urls.isEmpty else { return }
            if apk {
                Task { await importAPK(urls[0]) }
            } else {
                Task { await addFiles(urls) }
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button(L("OK"), role: .cancel) {}
        }
        .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .task {
            hasData = project.hasData
            await fetch()
        }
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
