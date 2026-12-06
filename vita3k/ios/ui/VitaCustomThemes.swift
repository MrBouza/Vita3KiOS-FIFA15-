// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UniformTypeIdentifiers
import WebKit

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
        Text(L("Custom themes made for modded PS Vitas work too: a zip or folder with a theme.xml. Get themes opens a library of thousands of them; tap Download on one and Hinoki installs it."))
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

/// A community theme library (psvt.ovh, the repository Imago and Custom Themes Manager users share
/// themes on) in a web view: what it downloads is installed as a theme
struct VitaThemeLibraryView: View {
    let installed: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model = VitaThemeLibraryModel()

    static let home = URL(string: "https://psvt.ovh/")!

    var body: some View {
        NavigationStack {
            VitaThemeWebView(model: model)
                .ignoresSafeArea(edges: .bottom)
                .overlay(alignment: .bottom) {
                    if let status = model.status {
                        Text(status)
                            .font(.footnote.weight(.semibold))
                            .padding(.horizontal, 14).padding(.vertical, 9)
                            .background(.ultraThinMaterial, in: Capsule())
                            .padding(.bottom, 18)
                    }
                }
                .navigationTitle(L("Theme library"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button(L("Done")) { dismiss() } }
                    ToolbarItemGroup(placement: .primaryAction) {
                        Button { model.web?.goBack() } label: { Image(systemName: "chevron.backward") }
                            .disabled(!model.canGoBack)
                        Button { model.web?.load(URLRequest(url: Self.home)) } label: { Image(systemName: "house") }
                    }
                }
        }
        .onAppear { model.installed = installed }
    }
}

@MainActor
final class VitaThemeLibraryModel: NSObject, ObservableObject, WKNavigationDelegate, WKDownloadDelegate {
    @Published var status: String?
    @Published var canGoBack = false
    weak var web: WKWebView?
    var installed: ((String) -> Void)?
    private var destinations: [ObjectIdentifier: URL] = [:]

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        let response = navigationResponse.response
        let disposition = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition") ?? ""
        let name = response.suggestedFilename?.lowercased() ?? ""
        let zip = name.hasSuffix(".zip") || response.mimeType == "application/zip" || response.mimeType == "application/x-zip-compressed"
        if zip || disposition.lowercased().contains("attachment") || !navigationResponse.canShowMIMEType {
            return .download
        }
        return .allow
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        navigationAction.shouldPerformDownload ? .download : .allow
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
        status = L("Downloading…")
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
        status = L("Downloading…")
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        canGoBack = webView.canGoBack
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String) async -> URL? {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("theme-downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent(UUID().uuidString + "-" + (suggestedFilename.isEmpty ? "theme.zip" : suggestedFilename))
        destinations[ObjectIdentifier(download)] = url
        return url
    }

    func downloadDidFinish(_ download: WKDownload) {
        guard let url = destinations.removeValue(forKey: ObjectIdentifier(download)) else { return }
        defer { try? FileManager.default.removeItem(at: url) }
        do {
            let id = try VitaThemeInstaller.install(from: url)
            status = String(format: L("Installed %@"), VitaTheme.load(id: id)?.name ?? id)
            installed?(id)
        } catch {
            status = error.localizedDescription
        }
        clearStatusSoon()
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        destinations.removeValue(forKey: ObjectIdentifier(download))
        status = error.localizedDescription
        clearStatusSoon()
    }

    private func clearStatusSoon() {
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 4_000_000_000)
            self?.status = nil
        }
    }
}

private struct VitaThemeWebView: UIViewRepresentable {
    let model: VitaThemeLibraryModel

    func makeUIView(context: Context) -> WKWebView {
        let web = WKWebView(frame: .zero, configuration: WKWebViewConfiguration())
        web.navigationDelegate = model
        web.allowsBackForwardNavigationGestures = true
        model.web = web
        web.load(URLRequest(url: VitaThemeLibraryView.home))
        return web
    }

    func updateUIView(_ web: WKWebView, context: Context) {}
}
