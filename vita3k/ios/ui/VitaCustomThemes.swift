// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UniformTypeIdentifiers

/// Custom PS Vita themes, the ones modded Vitas use (Custom Themes Manager, Imago, ThemeBUILDER): a folder
/// with a theme.xml and its pictures (and music), usually shared as a zip. Installed in ux0/theme/<id>, where
/// the home screen already finds official themes.
enum VitaThemeInstaller {
    enum Failure: LocalizedError {
        case noThemeXML, noPictures, unzip(String), copy(String)

        var errorDescription: String? {
            switch self {
            case .noThemeXML: L("This isn't a PS Vita theme: there is no theme.xml in it.")
            case .noPictures: L("This theme has no home screen pictures Hinoki can show.")
            case let .unzip(message): message.isEmpty ? L("The zip could not be opened.") : message
            case let .copy(message): message
            }
        }
    }

    static var themesFolder: String { (VitaFirmware.root as NSString).appendingPathComponent("ux0/theme") }

    /// Installs a theme from a zip or a folder; returns its id (the folder name in ux0/theme)
    static func install(from source: URL) throws -> String {
        let manager = FileManager.default
        let scoped = source.startAccessingSecurityScopedResource()
        defer { if scoped { source.stopAccessingSecurityScopedResource() } }

        let work = manager.temporaryDirectory.appendingPathComponent("theme-" + UUID().uuidString)
        try manager.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: work) }

        var root = source
        var isFolder: ObjCBool = false
        manager.fileExists(atPath: source.path, isDirectory: &isFolder)
        if !isFolder.boolValue {
            var message: UnsafeMutablePointer<CChar>?
            let ok = v3k_unzip(source.path, work.path, &message)
            let text = message.map { String(cString: $0) } ?? ""
            if let message { v3k_free_string(message) }
            guard ok else { throw Failure.unzip(text) }
            root = work
        }
        guard let themeFolder = findThemeXML(in: root, depth: 4)?.deletingLastPathComponent() else { throw Failure.noThemeXML }

        try manager.createDirectory(atPath: themesFolder, withIntermediateDirectories: true)
        let id = freeId(for: themeFolder.lastPathComponent == work.lastPathComponent
            ? source.deletingPathExtension().lastPathComponent : themeFolder.lastPathComponent)
        let destination = URL(fileURLWithPath: themesFolder).appendingPathComponent(id)
        do {
            try manager.copyItem(at: themeFolder, to: destination)
        } catch {
            throw Failure.copy(error.localizedDescription)
        }
        VitaTheme.forgetCache()
        guard VitaTheme.load(id: id) != nil else {
            try? manager.removeItem(at: destination)
            throw Failure.noPictures
        }
        return id
    }

    /// Only themes in ux0/theme can go (the built-in ones are drawn by the app)
    static func canRemove(_ id: String) -> Bool {
        id != VitaTheme.defaultId && !id.hasPrefix("style.") && id != "firmware" && !id.contains("/") && !id.isEmpty
    }

    static func remove(_ id: String) {
        guard canRemove(id) else { return }
        try? FileManager.default.removeItem(atPath: (themesFolder as NSString).appendingPathComponent(id))
        VitaTheme.forgetCache()
    }

    private static func findThemeXML(in folder: URL, depth: Int) -> URL? {
        let manager = FileManager.default
        let candidate = folder.appendingPathComponent("theme.xml")
        if manager.fileExists(atPath: candidate.path) { return candidate }
        guard depth > 0, let entries = try? manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey]) else { return nil }
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent })
            where entry.lastPathComponent != "__MACOSX" && !entry.lastPathComponent.hasPrefix(".") {
            if (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
               let found = findThemeXML(in: entry, depth: depth - 1) {
                return found
            }
        }
        return nil
    }

    /// A folder name of letters, digits, - and _ not used yet
    private static func freeId(for name: String) -> String {
        var base = String(name.unicodeScalars.map { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" ? Character($0) : "_" })
        base = String(base.prefix(48))
        if base.isEmpty || base == VitaTheme.defaultId || base == "firmware" { base = "CUSTOM_THEME" }
        var id = base
        var number = 2
        while FileManager.default.fileExists(atPath: (themesFolder as NSString).appendingPathComponent(id)) {
            id = "\(base)_\(number)"
            number += 1
        }
        return id
    }
}

/// Settings › Appearance: install, browse and remove custom themes
struct VitaCustomThemeButtons: View {
    @Binding var selection: String
    @State private var importing = false
    @State private var browsing = false
    @State private var message: String?

    var body: some View {
        Button {
            browsing = true
        } label: {
            Label(L("Get themes"), systemImage: "paintpalette")
        }
        Button {
            importing = true
        } label: {
            Label(L("Import theme (zip or folder)"), systemImage: "square.and.arrow.down")
        }
        if VitaThemeInstaller.canRemove(selection) {
            Button(role: .destructive) {
                VitaThemeInstaller.remove(selection)
                selection = VitaTheme.defaultId
                MenuMusic.shared.settingsChanged()
            } label: {
                Label(L("Remove this theme"), systemImage: "trash")
            }
        }
        Text(L("Custom themes made for modded PS Vitas work too: a zip or folder with a theme.xml. Get themes opens a library of thousands of them: tap one and Hinoki installs it."))
            .font(.caption).foregroundStyle(.secondary)
            .fileImporter(isPresented: $importing, allowedContentTypes: [.zip, .folder]) { result in
                guard case let .success(url) = result else { return }
                install(url)
            }
            .sheet(isPresented: $browsing) {
                VitaThemeLibraryView { id in
                    selection = id
                    MenuMusic.shared.settingsChanged()
                }
            }
            .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
                Button(L("OK"), role: .cancel) {}
            }
    }

    private func install(_ url: URL) {
        do {
            let id = try VitaThemeInstaller.install(from: url)
            selection = id
            MenuMusic.shared.settingsChanged()
            message = String(format: L("Installed %@"), VitaTheme.load(id: id)?.name ?? id)
        } catch {
            message = error.localizedDescription
        }
    }
}

/// A theme from psvt.ovh, the repository Imago and Custom Themes Manager users share themes on
struct PSVTTheme: Identifiable, Hashable {
    let id: UInt32
    /// sha1 used for the preview picture and the download
    let hash: String
    let title: String
    let subtitle: String
    let downloads: Int?

    var preview: URL? { URL(string: "https://wsrv.nl/?url=psvt.ovh/themes/\(hash).png&w=320&output=jpg&q=82&maxage=1y") }
    var download: URL? { URL(string: "http://psvt.ovh/download.php?id=\(hash)") }
}

/// The site's list pages, read the way Imago reads them (index.php?m=list&p=<page>&o=<sort>&s=<search>)
enum PSVTClient {
    enum Sort: String, CaseIterable, Identifiable {
        case downloads, trending, popular, id
        var id: String { rawValue }
        var title: String {
            switch self {
            case .downloads: L("Most downloaded")
            case .trending: L("Trending")
            case .popular: L("Popular")
            case .id: L("Newest")
            }
        }
    }

    static let host = "http://psvt.ovh"

    static func listURL(page: Int, sort: Sort, search: String) -> URL? {
        var components = URLComponents(string: host + "/index.php")
        var items = [URLQueryItem(name: "m", value: "list"), URLQueryItem(name: "p", value: String(page)), URLQueryItem(name: "o", value: sort.rawValue)]
        let query = search.trimmingCharacters(in: .whitespaces)
        if !query.isEmpty { items.append(URLQueryItem(name: "s", value: query)) }
        components?.queryItems = items
        return components?.url
    }

    static func page(_ page: Int, sort: Sort, search: String) async throws -> (themes: [PSVTTheme], pages: Int) {
        guard let url = listURL(page: page, sort: sort, search: search) else { return ([], 0) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 20
        let (data, _) = try await URLSession.shared.data(for: request)
        let html = String(decoding: data, as: UTF8.self)
        return parse(html)
    }

    static func parse(_ html: String) -> (themes: [PSVTTheme], pages: Int) {
        var pages = 1
        if let range = html.range(of: "<span class=\"small ms-1 text-nowrap\">of ") {
            pages = Int(html[range.upperBound...].prefix { $0.isNumber }) ?? 1
        }
        var themes: [PSVTTheme] = []
        let marker = "<a href=\"theme.php?id="
        var cursor = html.startIndex
        while let start = html.range(of: marker, range: cursor..<html.endIndex) {
            guard let end = html.range(of: "</a>", range: start.upperBound..<html.endIndex) else { break }
            cursor = end.upperBound
            let item = html[start.upperBound..<end.lowerBound]
            guard let tagEnd = item.firstIndex(of: ">"), item[..<tagEnd].contains("list-group-item-action") else { continue }
            guard let id = UInt32(item.prefix { $0.isNumber }) else { continue }
            var hash = ""
            if let image = item.range(of: "/themes/") {
                hash = String(item[image.upperBound...].prefix { $0.isHexDigit }.prefix(40)).lowercased()
            }
            let title = text(between: "<h5", and: "</h5>", in: item, stripOpeningTag: true)
            let subtitle = text(between: "<p class=\"mb-1 text-muted small\">", and: "</p>", in: item)
            let count = text(between: "<span class=\"badge bg-secondary rounded-pill fs-6\">", and: "<", in: item)
            guard hash.count == 40, !title.isEmpty else { continue }
            themes.append(PSVTTheme(id: id, hash: hash, title: title, subtitle: subtitle, downloads: parseCount(count)))
        }
        return (themes, pages)
    }

    private static func text(between open: String, and close: String, in source: Substring, stripOpeningTag: Bool = false) -> String {
        guard let a = source.range(of: open), let b = source.range(of: close, range: a.upperBound..<source.endIndex) else { return "" }
        var inner = source[a.upperBound..<b.lowerBound]
        if stripOpeningTag, let gt = inner.firstIndex(of: ">") { inner = inner[inner.index(after: gt)...] }
        // drop inline tags, decode the usual entities, squeeze spaces
        var plain = ""
        var inTag = false
        for character in inner {
            if character == "<" { inTag = true; plain.append(" "); continue }
            if character == ">" { inTag = false; continue }
            if !inTag { plain.append(character) }
        }
        let entities = ["&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#039;": "'", "&#39;": "'", "&apos;": "'", "&nbsp;": " "]
        for (entity, value) in entities { plain = plain.replacingOccurrences(of: entity, with: value) }
        return plain.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
    }

    /// "1,234" / "1.2k" / "3K"
    private static func parseCount(_ text: String) -> Int? {
        let lower = text.lowercased().replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespaces)
        guard !lower.isEmpty else { return nil }
        if lower.hasSuffix("k"), let value = Double(lower.dropLast()) { return Int(value * 1000) }
        if lower.hasSuffix("m"), let value = Double(lower.dropLast()) { return Int(value * 1_000_000) }
        return Int(lower.filter(\.isNumber))
    }

    /// Downloads a theme's zip and installs it; returns the new theme's id
    static func install(_ theme: PSVTTheme) async throws -> String {
        guard let url = theme.download else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        let (temporary, response) = try await URLSession.shared.download(for: request)
        if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
            try? FileManager.default.removeItem(at: temporary)
            throw URLError(.badServerResponse)
        }
        let name = theme.title.replacingOccurrences(of: "/", with: "-").trimmingCharacters(in: .whitespaces)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("theme-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let zip = folder.appendingPathComponent((name.isEmpty ? theme.hash : name) + ".zip")
        try FileManager.default.moveItem(at: temporary, to: zip)
        // on the main actor: VitaTheme's picture cache isn't thread-safe (theme zips are small)
        return try await MainActor.run { try VitaThemeInstaller.install(from: zip) }
    }
}

/// The theme library: thousands of community themes from psvt.ovh, searchable; tap one to install it
struct VitaThemeLibraryView: View {
    let installed: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var themes: [PSVTTheme] = []
    @State private var page = 0
    @State private var pages = 1
    @State private var sort: PSVTClient.Sort = .downloads
    @State private var search = ""
    @State private var loading = false
    @State private var failure: String?
    @State private var working: Set<String> = []
    @State private var done: Set<String> = []
    @State private var status: String?
    @State private var generation = 0

    private let columns = [GridItem(.adaptive(minimum: 150), spacing: 12)]

    var body: some View {
        NavigationStack {
            content
                .navigationTitle(L("Theme library"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
        }
    }

    private var content: some View {
        ScrollView {
            grid
            footer
        }
        .overlay(alignment: .bottom) { statusPill }
        .searchable(text: $search, prompt: L("Search themes"))
        .onSubmit(of: .search) { Task { await reload() } }
        .onChange(of: search) { value in
            if value.isEmpty { Task { await reload() } }
        }
        .onChange(of: sort) { _ in Task { await reload() } }
        .task {
            Self.growImageCache()
            if themes.isEmpty { await reload() }
        }
    }

    private var grid: some View {
        LazyVGrid(columns: columns, spacing: 14) {
            ForEach(themes) { (theme: PSVTTheme) in
                tile(theme).onAppear { appeared(theme) }
            }
        }
        .padding(12)
    }

    @ViewBuilder
    private var footer: some View {
        if loading {
            ProgressView().padding()
        } else if let failure {
            VStack(spacing: 8) {
                Text(failure).font(.footnote).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button(L("Try again")) { Task { await reload() } }
            }
            .padding()
        } else if themes.isEmpty {
            Text(L("No themes found.")).foregroundStyle(.secondary).padding()
        }
        Button(action: openSite) {
            Text(L("Themes from psvt.ovh, run by its community on donations.")).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(.bottom, 20)
    }

    @ViewBuilder
    private var statusPill: some View {
        if let status {
            Text(status)
                .font(.footnote.weight(.semibold))
                .padding(.horizontal, 14).padding(.vertical, 9)
                .background(.ultraThinMaterial, in: Capsule())
                .padding(.bottom, 18)
        }
    }

    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .cancellationAction) {
            Button(L("Done")) { dismiss() }
        }
        ToolbarItem(placement: .primaryAction) {
            Menu {
                Picker(L("Sort"), selection: $sort) {
                    ForEach(PSVTClient.Sort.allCases) { (option: PSVTClient.Sort) in
                        Text(option.title).tag(option)
                    }
                }
            } label: {
                Image(systemName: "arrow.up.arrow.down")
            }
        }
    }

    /// Previews are kept on disk (the image service lets them be cached for a year): scrolling back, or
    /// opening the library again, doesn't download them again. The default cache is too small for a grid.
    private static func growImageCache() {
        let cache = URLCache.shared
        if cache.diskCapacity < 96 << 20 || cache.memoryCapacity < 24 << 20 {
            cache.memoryCapacity = max(cache.memoryCapacity, 24 << 20)
            cache.diskCapacity = max(cache.diskCapacity, 96 << 20)
        }
    }

    private func appeared(_ theme: PSVTTheme) {
        guard theme.id == themes.last?.id else { return }
        Task { await loadMore() }
    }

    private func openSite() {
        if let url = URL(string: PSVTClient.host) { openURL(url) }
    }

    private func tile(_ theme: PSVTTheme) -> some View {
        Button { Task { await install(theme) } } label: {
            VStack(alignment: .leading, spacing: 6) {
                preview(theme)
                Text(theme.title).font(.footnote.weight(.semibold)).lineLimit(1)
                if let downloads = theme.downloads {
                    Label(String(downloads), systemImage: "arrow.down.circle").font(.caption2).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(working.contains(theme.hash))
    }

    private func preview(_ theme: PSVTTheme) -> some View {
        AsyncImage(url: theme.preview) { (phase: AsyncImagePhase) in
            if let image = phase.image {
                image.resizable().aspectRatio(contentMode: .fill)
            } else {
                Rectangle().fill(Color.secondary.opacity(0.15))
            }
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .overlay { badge(theme) }
    }

    @ViewBuilder
    private func badge(_ theme: PSVTTheme) -> some View {
        if working.contains(theme.hash) {
            ProgressView().padding(10).background(.ultraThinMaterial, in: Circle())
        } else if done.contains(theme.hash) {
            Image(systemName: "checkmark.circle.fill").font(.title).foregroundStyle(.white, .green)
        }
    }

    private func reload() async {
        generation += 1
        themes = []
        page = 0
        pages = 1
        failure = nil
        await loadMore()
    }

    private func loadMore() async {
        guard !loading, page < pages else { return }
        let ticket = generation
        loading = true
        defer { loading = false }
        do {
            let result = try await PSVTClient.page(page + 1, sort: sort, search: search)
            guard ticket == generation else { return }
            page += 1
            pages = max(result.pages, page)
            let known = Set(themes.map(\.id))
            themes += result.themes.filter { !known.contains($0.id) }
            if result.themes.isEmpty { pages = page }
            failure = nil
        } catch {
            guard ticket == generation else { return }
            failure = String(format: L("The theme library could not be reached: %@"), error.localizedDescription)
        }
    }

    private func install(_ theme: PSVTTheme) async {
        working.insert(theme.hash)
        status = String(format: L("Downloading %@…"), theme.title)
        defer { working.remove(theme.hash) }
        do {
            let id = try await PSVTClient.install(theme)
            done.insert(theme.hash)
            installed(id)
            status = String(format: L("Installed %@"), VitaTheme.load(id: id)?.name ?? theme.title)
        } catch {
            status = error.localizedDescription
        }
        let shown = status
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            if status == shown { status = nil }
        }
    }
}
