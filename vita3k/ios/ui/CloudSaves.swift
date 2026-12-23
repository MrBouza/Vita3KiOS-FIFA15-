// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Cloud saves: PS Vita and 3DS saves kept in a folder the player picks in iCloud Drive (or any other
// cloud folder the Files app shows), so they follow them to their other iPhone or iPad.
//
// Sideloaded apps can't use Apple's own iCloud storage (it needs an entitlement that SideStore,
// LiveContainer and developer certificates don't give), but a folder picked in the Files app works for
// any app, and iCloud Drive syncs it. Each game's save is copied there as a folder, with a small
// manifest saying when it last changed and on which device:
//
//   <folder>/PS Vita/<save ID>/...            <folder>/PS Vita/<save ID>.hinoki.json
//   <folder>/3DS/<title ID>/...               <folder>/3DS/<title ID>.hinoki.json
//   <folder>/Older saves/<system>/<ID>/<date> <device>/...   what was replaced
//
// A save is downloaded before its game starts and uploaded when the game ends. When it isn't certain which save
// follows from which, the player is asked (CloudSync.swift has the rules).

import Foundation
import SwiftUI
import UIKit

@MainActor
final class CloudSaves: ObservableObject {
    static let shared = CloudSaves()

    @Published private(set) var folderName: String?
    @Published private(set) var inICloud = false
    @Published private(set) var syncing = false
    @Published private(set) var status = ""
    @Published private(set) var lastSync: Date?
    /// Games whose saves differ: nothing is copied until the player has chosen
    @Published private(set) var questions: [CloudQuestion] = []

    private nonisolated static let bookmarkKey = "v3k.cloud.bookmark"
    nonisolated static let queue = DispatchQueue(label: "hinoki.cloud-saves", qos: .utility)
    /// The game started last (its save is uploaded when the library comes back)
    private var playing: GameApp?
    /// The player was told about open questions in this run
    private var told = false

    private init() {
        refreshFolder()
        lastSync = UserDefaults.standard.object(forKey: "v3k.cloud.lastSync") as? Date
    }

    var isOn: Bool { folderName != nil && (UserDefaults.standard.object(forKey: "v3k.cloud.enabled") as? Bool ?? true) }
    private var withGames: Bool { UserDefaults.standard.object(forKey: "v3k.cloud.atLaunch") as? Bool ?? true }

    // MARK: Folder

    func choose(_ url: URL) -> String? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
            UserDefaults.standard.set(true, forKey: "v3k.cloud.enabled")
            // a new folder: nothing is known about what it holds
            forgetRecords()
            refreshFolder()
            return nil
        } catch {
            return "Hinoki couldn't keep access to that folder: \(error.localizedDescription)"
        }
    }

    func forgetFolder() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        forgetRecords()
        refreshFolder()
        status = ""
    }

    private func refreshFolder() {
        guard let url = Self.resolveFolder() else {
            folderName = nil
            inICloud = false
            return
        }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        folderName = url.lastPathComponent
        inICloud = (try? url.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) ?? url.path.contains("Mobile Documents")
    }

    nonisolated static func resolveFolder() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey) else { return nil }
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        if stale {
            let access = url.startAccessingSecurityScopedResource()
            if let fresh = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                UserDefaults.standard.set(fresh, forKey: bookmarkKey)
            }
            if access { url.stopAccessingSecurityScopedResource() }
        }
        return url
    }

    private func forgetRecords() {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix(CloudSync.recordPrefix) {
            UserDefaults.standard.removeObject(forKey: key)
        }
        questions = []
    }

    private func sync() -> CloudSync? {
        guard isOn, let folder = Self.resolveFolder() else { return nil }
        return CloudSync(root: folder, defaults: .standard, backups: Self.backups)
    }

    private static var backups: URL {
        URL(fileURLWithPath: NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)[0]).appendingPathComponent("Save Backups", isDirectory: true)
    }

    // MARK: What to sync

    func item(for app: GameApp) -> CloudSaveItem? {
        if app.isSwitch { return nil }
        if app.is3DS {
            guard let path = takeString(v3k_n3ds_save_folder(app.titleId)) else { return nil }
            return CloudSaveItem(system: "3DS", id: app.titleId, title: app.title, local: URL(fileURLWithPath: path), device: UIDevice.current.name)
        }
        guard let path = takeString(v3k_save_folder(app.titleId)) else { return nil }
        let url = URL(fileURLWithPath: path)
        return CloudSaveItem(system: "PS Vita", id: url.lastPathComponent, title: app.title, local: url, device: UIDevice.current.name)
    }

    func lastSynced(_ app: GameApp) -> Date? {
        guard let item = item(for: app) else { return nil }
        return (UserDefaults.standard.object(forKey: CloudSync.recordKey(item, "at")) as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    // MARK: Sync points

    /// Before a game starts: its save from the cloud if it's newer there. The game starts when that's
    /// done, or after 15 seconds at most (a late download is then dropped, never put under a running game).
    /// When both sides have their own save, the player chooses first.
    func beforeLaunch(_ app: GameApp, then launch: @escaping () -> Void) {
        playing = app
        guard let item = item(for: app) else { return launch() }
        guard withGames, let sync = sync() else {
            CloudGate.setRunning(item)
            return launch()
        }
        let gate = CloudGate()
        var launched = false
        let go = {
            guard !launched else { return }
            launched = true
            gate.close()
            CloudGate.setRunning(item)
            launch()
        }
        syncing = true
        status = "Checking the cloud save of \(app.title)…"
        Self.queue.async {
            let result = sync.sync(item, gate: gate, atLaunch: true)
            DispatchQueue.main.async {
                self.finished([(item, result)])
                guard case .asks(let question) = result, !launched else { return go() }
                launched = true // (the 15 seconds are over: it waits for the player)
                let start = {
                    gate.close()
                    CloudGate.setRunning(item)
                    launch()
                }
                self.ask(question) { answer in
                    guard let answer else { return start() }
                    self.answer(question, answer, then: start)
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            if !launched {
                v3k_log_ui("Cloud saves: \(app.title) took too long to download, starting with the save on this device")
                self.status = "The cloud save of \(app.title) took too long: the game used the save on this device."
                go()
            }
        }
    }

    /// Back in the library after a game: its save goes up
    func gameEnded() {
        CloudGate.setRunning(nil)
        guard let app = playing else { return }
        playing = nil
        guard withGames, let item = item(for: app), let sync = sync() else { return }
        syncing = true
        status = "Uploading the save of \(app.title)…"
        Self.queue.async {
            let result = sync.sync(item, gate: CloudGate())
            DispatchQueue.main.async { self.finished([(item, result)]) }
        }
    }

    /// Every game with a save, both ways (Sync now, and when the app opens)
    func syncAll(_ apps: [GameApp]) {
        guard !syncing, let sync = sync() else { return }
        let items = apps.compactMap { item(for: $0) }
        guard !items.isEmpty else { return }
        syncing = true
        status = "Syncing \(items.count) save\(items.count == 1 ? "" : "s")…"
        Self.queue.async {
            let results = items.map { ($0, sync.sync($0, gate: CloudGate())) }
            DispatchQueue.main.async {
                self.finished(results)
                // (when a game starts it asks by itself)
                if !self.questions.isEmpty, !self.told {
                    self.told = true
                    LibraryHost.model.lastMessage = L("Some games have a different save on this device and in the cloud. Nothing was replaced. Choose which one to keep in Settings › Cloud saves, or when you start the game.")
                }
            }
        }
    }

    private func finished(_ results: [(CloudSaveItem, CloudSyncResult)]) {
        syncing = false
        var up = 0, down = 0, open = 0, errors: [String] = []
        for (item, result) in results {
            questions.removeAll { $0.id == "\(item.system)/\(item.id)" }
            switch result {
            case .uploaded: up += 1
            case .downloaded: down += 1
            case .asks(let question):
                open += 1
                questions.append(question)
                v3k_log_ui("Cloud saves: \(item.title): different saves here and in the cloud (\(question.reason)), the player chooses")
            case .failed(let why): errors.append("\(item.title): \(why)")
            case .nothing: break
            }
        }
        var parts: [String] = []
        if up > 0 { parts.append("\(up) uploaded") }
        if down > 0 { parts.append("\(down) downloaded") }
        if open > 0 { parts.append(L("your choice is needed")) }
        status = (parts.isEmpty && errors.isEmpty ? "Up to date" : parts.joined(separator: ", ")) + (errors.isEmpty ? "" : (parts.isEmpty ? "" : "\n") + errors.joined(separator: "\n"))
        if errors.isEmpty {
            lastSync = Date()
            UserDefaults.standard.set(lastSync, forKey: "v3k.cloud.lastSync")
        }
        for line in errors { v3k_log_ui("Cloud saves: \(line)") }
    }

    // MARK: The player's choice

    func answer(_ question: CloudQuestion, _ answer: CloudAnswer, then done: (() -> Void)? = nil) {
        guard let sync = sync() else {
            done?()
            return
        }
        syncing = true
        Self.queue.async {
            let result = sync.answer(question, answer, gate: CloudGate())
            DispatchQueue.main.async {
                v3k_log_ui("Cloud saves: \(question.item.title): the player chose \(answer)")
                self.finished([(question.item, result)])
                if case .failed(let why) = result {
                    self.questions.append(question) // still open
                    if done == nil { LibraryHost.model.lastMessage = "\(question.item.title): \(why)" }
                }
                done?()
            }
        }
    }

    func olderSaves(_ app: GameApp, then done: @escaping ([OlderSave]) -> Void) {
        guard let item = item(for: app), let sync = sync() else { return done([]) }
        Self.queue.async {
            let saves = sync.olderSaves(item)
            DispatchQueue.main.async { done(saves) }
        }
    }

    func restore(_ save: OlderSave, for app: GameApp, then done: @escaping (String) -> Void) {
        guard !syncing, let item = item(for: app), let sync = sync() else { return }
        syncing = true
        Self.queue.async {
            let result = sync.restore(save, for: item)
            DispatchQueue.main.async {
                self.finished([(item, result)])
                if case .failed(let why) = result { done(why) } else { done(L("That save is in use again, on this device and in the cloud.")) }
            }
        }
    }

    static func size(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file) }

    struct Choice: Identifiable {
        let title: String
        let answer: CloudAnswer
        var id: String { title }
    }

    static func answers(to question: CloudQuestion) -> [Choice] {
        [Choice(title: L("Use the cloud save"), answer: .cloud),
         question.reason == .deletedHere ? Choice(title: L("Start over"), answer: .startOver) : Choice(title: L("Use this device's save"), answer: .device)]
    }

    static func describe(_ question: CloudQuestion) -> String {
        func line(_ name: String, _ info: SaveInfo) -> String {
            let date = Date(timeIntervalSince1970: info.modified).formatted(date: .abbreviated, time: .shortened)
            return "\(name): " + [date, info.bytes.map { size($0) }].compactMap { $0 }.joined(separator: ", ")
        }
        var lines: [String] = []
        if let here = question.here { lines.append(line(L("This device"), here)) }
        lines.append(line(question.cloud.device == "?" ? L("Cloud") : "\(L("Cloud")) (\(question.cloud.device))", question.cloud))
        return lines.joined(separator: "\n")
    }

    /// Asks over the library. No answer: the game starts with what is on this device, and the question stays open.
    private func ask(_ question: CloudQuestion, then done: @escaping (CloudAnswer?) -> Void) {
        guard let presenter = N3DSLauncher.topController() else { return done(nil) }
        let why: String
        switch question.reason {
        case .firstSync: why = L("This device and the cloud each have a save of this game. If you just moved to this device, you probably want the cloud save.")
        case .bothChanged: why = L("This game was saved on this device and on another one since the last sync.")
        case .muchSmaller: why = L("One of the two saves holds much less than the other. It may be a new game.")
        case .deletedHere: why = L("There is no save of this game on this device any more, but there is one in the cloud.")
        }
        let alert = UIAlertController(title: L("Which save do you want to use?"), message: "\(question.item.title)\n\n\(why)\n\n\(Self.describe(question))\n\n\(L("The other one is kept."))", preferredStyle: .alert)
        for choice in Self.answers(to: question) {
            alert.addAction(UIAlertAction(title: choice.title, style: .default) { _ in done(choice.answer) })
        }
        alert.addAction(UIAlertAction(title: L("Decide later"), style: .cancel) { _ in done(nil) })
        presenter.present(alert, animated: true)
    }
}

// MARK: - Settings › Cloud saves

struct CloudSavesView: View {
    @EnvironmentObject var model: LibraryModel
    @ObservedObject private var cloud = CloudSaves.shared
    @AppStorage("v3k.cloud.enabled") private var enabled = true
    @AppStorage("v3k.cloud.atLaunch") private var atLaunch = true
    @State private var picking = false
    @State private var message: String?
    @State private var confirmForget = false
    @State private var exporting = false
    @State private var exported: URL?
    @State private var question: CloudQuestion?

    var body: some View {
        Form {
            if !cloud.questions.isEmpty {
                Section {
                    ForEach(cloud.questions) { open in
                        Button { question = open } label: {
                            VStack(alignment: .leading, spacing: 3) {
                                Label(open.item.title, systemImage: "exclamationmark.arrow.triangle.2.circlepath")
                                Text(CloudSaves.describe(open)).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                } header: {
                    Text("Choose a save")
                } footer: {
                    Text("These games have a different save on this device and in the cloud. Nothing is replaced until you choose, and the other save is kept.")
                }
            }
            Section {
                if let name = cloud.folderName {
                    LabeledRow("Folder") {
                        Label(name, systemImage: cloud.inICloud ? "icloud.fill" : "folder.fill")
                            .foregroundStyle(cloud.inICloud ? Color.accentColor : Color.secondary)
                    }
                    Toggle("Cloud saves", isOn: $enabled)
                    Toggle("Sync when a game starts and ends", isOn: $atLaunch)
                    Toggle(isOn: Binding(get: { CloudSettings.enabled }, set: {
                        UserDefaults.standard.set($0, forKey: CloudSettings.key)
                        if $0 { CloudSettings.sync(inGame: false) }
                    })) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Sync settings too")
                            Text("Your Settings choices (themes, controls, HUD, music, 3DS options) follow you to your other devices that use this folder. Screen layouts, the 3DS resolution and JIT stay per device.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .disabled(!enabled)
                    Button {
                        cloud.syncAll(model.apps)
                    } label: {
                        HStack {
                            Label("Sync now", systemImage: "arrow.triangle.2.circlepath.icloud")
                            Spacer()
                            if cloud.syncing { ProgressView() }
                        }
                    }
                    .disabled(cloud.syncing || !enabled)
                    Button("Choose another folder") { picking = true }
                    Button("Stop using this folder", role: .destructive) { confirmForget = true }
                } else {
                    Button {
                        picking = true
                    } label: {
                        Label("Choose a folder in iCloud Drive", systemImage: "icloud.and.arrow.up")
                    }
                }
            } header: {
                Text("Cloud saves")
            } footer: {
                Text("Pick (or make) a folder such as iCloud Drive › Hinoki Saves. PS Vita and 3DS saves are copied there and iCloud keeps them on all your devices: on another iPhone or iPad, pick the same folder in Hinoki. A save is downloaded before its game starts and uploaded when you quit. If both have changed, or a game is synced here for the first time, Hinoki asks which one to keep. A save that is replaced is kept, and you can have it back from the list of games below.\n\nHinoki is sideloaded, so it can't use Apple's private iCloud storage; a folder in iCloud Drive works the same way. Any cloud folder the Files app shows (Google Drive, OneDrive, Dropbox) works too.")
            }

            Section {
                Button {
                    exportAll()
                } label: {
                    HStack {
                        Label("Export all saves", systemImage: "square.and.arrow.up.on.square")
                        Spacer()
                        if exporting { ProgressView() }
                    }
                }
                .disabled(exporting)
            } header: {
                Text("Without a cloud folder")
            } footer: {
                Text("Every PS Vita and 3DS save in one file, to send with AirDrop, Messages or Files. On the other device open the file with Hinoki (or put it in Files › Hinoki › Import, or use + in the library): the saves of the games installed there are put back, and what they replace goes to Save Backups. Works however Hinoki was installed, developer certificates included.")
            }

            if cloud.folderName != nil {
                Section("Status") {
                    if !cloud.status.isEmpty {
                        Text(cloud.status).font(.footnote)
                    }
                    LabeledRow("Last sync") {
                        Text(cloud.lastSync.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? "Never")
                    }
                }
                Section {
                    ForEach(model.apps.filter { cloud.item(for: $0) != nil }) { app in
                        NavigationLink {
                            OlderSavesView(app: app)
                        } label: {
                        HStack {
                            if let icon = app.icon {
                                Image(uiImage: icon).resizable().frame(width: 30, height: 30).clipShape(RoundedRectangle(cornerRadius: 7))
                            }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(app.title).lineLimit(1)
                                Text(app.is3DS ? "3DS" : "PS Vita").font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Text(cloud.lastSynced(app).map { $0.formatted(.relative(presentation: .named)) } ?? "Not synced")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        }
                    }
                } header: {
                    Text("Games")
                } footer: {
                    Text("Tap a game to see its older saves.")
                }
            }
        }
        .confirmationDialog(question?.item.title ?? "", isPresented: Binding(get: { question != nil }, set: { if !$0 { question = nil } }), titleVisibility: .visible, presenting: question) { open in
            ForEach(CloudSaves.answers(to: open)) { choice in
                Button(choice.title) { cloud.answer(open, choice.answer) }
            }
        } message: { open in
            Text(CloudSaves.describe(open))
        }
        .navigationTitle("Cloud saves")
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                message = cloud.choose(url)
                if message == nil { cloud.syncAll(model.apps) }
            case .failure(let error):
                // Some signing methods (a developer certificate in particular) leave Hinoki without the
                // system's folder picker: say so instead of doing nothing
                message = String(format: NSLocalizedString("iOS didn't let Hinoki open the folder picker (%@). This happens with some ways of installing it, a developer certificate in particular. Installed with SideStore, AltStore or LiveContainer it works. Meanwhile your saves are in Files › On My iPhone › Hinoki, to copy by hand.", comment: ""), error.localizedDescription)
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
        .sheet(isPresented: Binding(get: { exported != nil }, set: { if !$0 { exported = nil } })) {
            if let exported { ShareSheet(items: [exported]) }
        }
        .confirmationDialog("Stop using this folder?", isPresented: $confirmForget, titleVisibility: .visible) {
            Button("Stop using it", role: .destructive) { cloud.forgetFolder() }
        } message: {
            Text("Nothing is deleted: the saves stay on this device and in the folder.")
        }
    }

    private func exportAll() {
        exporting = true
        let apps = model.apps
        let device = UIDevice.current.name
        Task.detached(priority: .userInitiated) {
            let result = SaveTransfer.export(apps: apps, device: device)
            await MainActor.run {
                exporting = false
                switch result {
                case .success(let (url, _)): exported = url
                case .failure(let error): message = error.text
                }
            }
        }
    }
}

/// The saves of a game that were replaced: any of them can be had back
struct OlderSavesView: View {
    let app: GameApp
    @ObservedObject private var cloud = CloudSaves.shared
    @State private var saves: [OlderSave]?
    @State private var chosen: OlderSave?
    @State private var message: String?

    var body: some View {
        Form {
            Section {
                if let saves {
                    if saves.isEmpty { Text("No older saves yet").foregroundStyle(.secondary) }
                    ForEach(saves) { save in
                        Button { chosen = save } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(save.date.map { $0.formatted(date: .abbreviated, time: .shortened) } ?? save.folder.lastPathComponent)
                                Text([save.place, save.bytes.map { CloudSaves.size($0) }].compactMap { $0 }.joined(separator: ", "))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(cloud.syncing)
                    }
                } else {
                    ProgressView()
                }
            } footer: {
                Text("Tap a save to use it again. The save you have now is kept here too.")
            }
        }
        .navigationTitle(app.title)
        .onAppear { load() }
        .confirmationDialog("Use this save?", isPresented: Binding(get: { chosen != nil }, set: { if !$0 { chosen = nil } }), titleVisibility: .visible, presenting: chosen) { save in
            Button("Use this save") {
                cloud.restore(save, for: app) { text in
                    message = text
                    load()
                }
            }
        }
        .alert(message ?? "", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("OK", role: .cancel) {}
        }
    }

    private func load() {
        cloud.olderSaves(app) { saves = $0 }
    }
}
