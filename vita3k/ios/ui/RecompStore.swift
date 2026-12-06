// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI

/// Recomp store: recompiled and decompiled ports with iPhone builds. The list is dist/recomp-store.json
/// (editable without a new build); each app comes from its project's own latest GitHub release, and is
/// installed by the player's sideloading app. Hinoki never provides game files: every port needs the
/// player's own copy of its game.
struct RecompProject: Codable, Identifiable, Hashable {
    let id: String
    let name: String
    let game: String
    let console: String
    let kind: String
    let repo: String
    let summary: String
    let requires: String
    let asset: String
}

private struct RecompCatalog: Codable {
    let projects: [RecompProject]
}

struct RecompRelease {
    let version: String
    let ipa: URL?
    let page: URL
}

@MainActor
final class RecompStore: ObservableObject {
    @Published var projects: [RecompProject] = []
    @Published var loading = false
    @Published var failure: String?

    static let source = URL(string: "https://raw.githubusercontent.com/oledz-i/Hinoki/main/dist/recomp-store.json")!
    private static var cacheFile: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("recomp-store.json")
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

    /// The project's latest release, and in it the iPhone app matching its pattern
    static func latestRelease(of project: RecompProject) async throws -> RecompRelease {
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
        if let http = response as? HTTPURLResponse, http.statusCode == 404 {
            throw URLError(.fileDoesNotExist, userInfo: [NSLocalizedDescriptionKey: L("This project has no release yet.")])
        }
        let release = try JSONDecoder().decode(Release.self, from: data)
        let pattern = try? NSRegularExpression(pattern: project.asset)
        let ipa = release.assets.first { asset in
            let range = NSRange(asset.name.startIndex..., in: asset.name)
            return pattern?.firstMatch(in: asset.name, range: range) != nil || (pattern == nil && asset.name.lowercased().hasSuffix(".ipa"))
        }
        return RecompRelease(version: release.tag_name, ipa: ipa?.browser_download_url, page: release.html_url)
    }
}

struct RecompStoreView: View {
    @StateObject private var store = RecompStore()

    var body: some View {
        List {
            Section {
                Label(L("Every app here needs your own copy of its game. Hinoki doesn't provide game files."), systemImage: "exclamationmark.shield")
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
                            Text("\(project.game) · \(project.console)").font(.caption).foregroundStyle(.secondary)
                            Text(project.kind).font(.caption2).foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            } footer: {
                Text(L("Ports from their own projects, installed by your sideloading app (SideStore, AltStore, LiveContainer…) or saved to Files."))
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
    @Environment(\.openURL) private var openURL
    @State private var release: RecompRelease?
    @State private var failure: String?
    @State private var confirmed = false

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 6) {
                    Text(project.name).font(.title3.weight(.bold))
                    Text("\(project.game) · \(project.console) · \(project.kind)").font(.caption).foregroundStyle(.secondary)
                    Text(project.summary).font(.subheadline).padding(.top, 4)
                }
                .padding(.vertical, 4)
            }
            Section(L("You need")) {
                Label(project.requires, systemImage: "opticaldisc")
                Toggle(L("I have my own copy of this game"), isOn: $confirmed)
            }
            Section {
                if let release {
                    LabeledContent(L("Latest release"), value: release.version)
                    if let ipa = release.ipa {
                        Button { install(ipa, scheme: "sidestore") } label: { Label(L("Install with SideStore"), systemImage: "arrow.down.app") }
                            .disabled(!confirmed)
                        Button { install(ipa, scheme: "altstore") } label: { Label(L("Install with AltStore"), systemImage: "arrow.down.app") }
                            .disabled(!confirmed)
                        Button { install(ipa, scheme: "livecontainer") } label: { Label(L("Install with LiveContainer"), systemImage: "shippingbox") }
                            .disabled(!confirmed)
                        Button { openURL(ipa) } label: { Label(L("Download the app (.ipa)"), systemImage: "square.and.arrow.down") }
                            .disabled(!confirmed)
                    } else {
                        Text(L("This release has no ready iPhone app: the project's page says how to get it."))
                            .foregroundStyle(.secondary)
                    }
                    Button { openURL(release.page) } label: { Label(L("Release notes"), systemImage: "doc.text") }
                } else if let failure {
                    Text(failure).foregroundStyle(.secondary)
                    Button(L("Try again")) { Task { await fetch() } }
                } else {
                    HStack { ProgressView(); Text(L("Looking for the latest release…")).foregroundStyle(.secondary) }
                }
                if let page = URL(string: "https://github.com/\(project.repo)") {
                    Button { openURL(page) } label: { Label(L("Project page"), systemImage: "globe") }
                }
            } footer: {
                Text(L("The app is the project's own: Hinoki only fetches its latest release. Install it like any other sideloaded app, then give it your game files as its project page explains."))
            }
        }
        .navigationTitle(project.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { await fetch() }
    }

    private func fetch() async {
        failure = nil
        do {
            release = try await RecompStore.latestRelease(of: project)
        } catch {
            failure = error.localizedDescription
        }
    }

    /// The sideloading apps' own install links (scheme://install?url=)
    private func install(_ ipa: URL, scheme: String) {
        var components = URLComponents()
        components.scheme = scheme
        components.host = "install"
        components.queryItems = [URLQueryItem(name: "url", value: ipa.absoluteString)]
        guard let url = components.url else { return }
        openURL(url) { accepted in
            // that app isn't installed: the download link instead
            if !accepted { openURL(ipa) }
        }
    }
}
