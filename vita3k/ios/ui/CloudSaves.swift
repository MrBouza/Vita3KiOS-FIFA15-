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
//
// A save is downloaded before its game starts and uploaded when the game ends. Dates alone never decide
// what is replaced: a fresh, nearly empty save is newer than years of progress. So the player is asked,
// and nothing is touched until they answer, when
//   - both sides changed since the last sync (or this is the first one) and they differ, or
//   - the save about to be put in place has fewer files, or much less in it, than the one it replaces.
// What gets replaced is always kept: in Save Backups on this device, or in the cloud folder as
//   <folder>/PS Vita/Backups/<save ID>/<date>/...   (the last 10, and the biggest one whatever its age)

import Foundation
import SwiftUI
import UIKit

struct CloudSaveItem: Sendable {
    let system: String // "PS Vita" or "3DS"
    let id: String // folder name in the cloud: the Vita save ID or the 3DS title ID
    let title: String
    let local: URL
    let device: String // this device's name, written in the manifest
}

enum CloudSyncResult: Sendable {
    case nothing, uploaded, downloaded
    case conflict(CloudConflict)
    case failed(String)
}

/// What a save folder holds, to compare two of them
struct SaveSummary: Sendable, Equatable {
    var files: [String: Int64] = [:] // path inside the folder: size (-1: not on this device yet, size unknown)
    var newest: Double = 0 // the latest change to any file

    var isEmpty: Bool { files.isEmpty }
    var bytes: Int64 { files.values.reduce(0) { $0 + max($1, 0) } }
    /// Changes when files come, go or change size, whatever their dates say (a save put back by hand is older)
    var signature: String { "\(files.count):\(bytes)" }

    /// Would putting `other` in this save's place lose something? Fewer files, less than half the data, or
    /// a file cut to less than half. (A game that renames its files keeps their number: that's fine.)
    func losesProgress(to other: SaveSummary) -> Bool {
        if isEmpty { return false }
        if other.files.count < files.count { return true }
        let sizesKnown = !files.values.contains(-1) && !other.files.values.contains(-1)
        if sizesKnown && other.bytes < bytes / 2 { return true }
        return files.contains { name, size in
            guard size >= 4096, let now = other.files[name], now >= 0 else { return false }
            return now < size / 2
        }
    }
}

/// Two saves of a game that the player has to choose between
struct CloudConflict: Sendable {
    enum Reason: Sendable { case bothChanged, cloudHasMore, deviceHasMore, cloudIncomplete }
    let item: CloudSaveItem
    let reason: Reason
    let local: SaveSummary
    let cloud: SaveSummary
    var key: String { "\(item.system)/\(item.id)" }
}

enum CloudChoice: Sendable { case ask, keepDevice, useCloud }

@MainActor
final class CloudSaves: ObservableObject {
    static let shared = CloudSaves()

    @Published private(set) var folderName: String?
    @Published private(set) var inICloud = false
    @Published private(set) var syncing = false
    @Published private(set) var status = ""
    @Published private(set) var lastSync: Date?
    /// Saves that wait for the player's choice: neither side is touched meanwhile
    @Published private(set) var conflicts: [CloudConflict] = []
    /// "Decide later": not asked again until the next game end or Sync now (Settings still lists them)
    private var postponed = Set<String>()
    private var asking = false

    private nonisolated static let bookmarkKey = "v3k.cloud.bookmark"
    nonisolated static let queue = DispatchQueue(label: "hinoki.cloud-saves", qos: .utility)
    /// The game started last (its save is uploaded when the library comes back)
    private var playing: GameApp?

    private init() {
        refreshFolder()
        lastSync = UserDefaults.standard.object(forKey: "v3k.cloud.lastSync") as? Date
    }

    var isOn: Bool { folderName != nil && (UserDefaults.standard.object(forKey: "v3k.cloud.enabled") as? Bool ?? true) }

    // MARK: Folder

    func choose(_ url: URL) -> String? {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(data, forKey: Self.bookmarkKey)
            UserDefaults.standard.set(true, forKey: "v3k.cloud.enabled")
            // a new folder: nothing is known about what it holds
            Self.forgetRecords()
            conflicts = []
            postponed = []
            refreshFolder()
            return nil
        } catch {
            return "Hinoki couldn't keep access to that folder: \(error.localizedDescription)"
        }
    }

    func forgetFolder() {
        UserDefaults.standard.removeObject(forKey: Self.bookmarkKey)
        Self.forgetRecords()
        conflicts = []
        postponed = []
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

    private nonisolated static func forgetRecords() {
        for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasPrefix("v3k.cloud.rec.") {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    // MARK: What to sync

    func item(for app: GameApp) -> CloudSaveItem? {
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
        return (UserDefaults.standard.object(forKey: Self.recordKey(item, "at")) as? Double).map { Date(timeIntervalSince1970: $0) }
    }

    // MARK: Sync points

    /// Before a game starts: its save from the cloud if it's newer there. The game starts when that's
    /// done, or after 15 seconds at most (a late download is then dropped, never put under a running game).
    /// When there's a choice to make, it starts once the player made it.
    func beforeLaunch(_ app: GameApp, then launch: @escaping () -> Void) {
        playing = app
        guard isOn, UserDefaults.standard.object(forKey: "v3k.cloud.atLaunch") as? Bool ?? true, let item = item(for: app),
              let folder = Self.resolveFolder() else {
            launch()
            return
        }
        let gate = CloudGate()
        var launched = false
        var waitingForChoice = false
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
            let result = CloudSync.sync(item, root: folder, gate: gate)
            DispatchQueue.main.async {
                self.finished([(item, result)])
                guard !launched, case .conflict(let conflict) = result else {
                    go()
                    return
                }
                waitingForChoice = true
                self.ask(conflict) { choice in
                    guard choice != .ask else {
                        go()
                        return
                    }
                    self.resolve(conflict, choice, gate: gate, then: go)
                    // a cloud save that doesn't come down (no network) doesn't keep the game from starting
                    DispatchQueue.main.asyncAfter(deadline: .now() + 60) { go() }
                }
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 15) {
            if !launched && !waitingForChoice {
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
        guard isOn, let item = item(for: app), let folder = Self.resolveFolder() else { return }
        syncing = true
        status = "Uploading the save of \(app.title)…"
        postponed.remove("\(item.system)/\(item.id)")
        Self.queue.async {
            let result = CloudSync.sync(item, root: folder, gate: CloudGate())
            DispatchQueue.main.async {
                self.finished([(item, result)])
                self.askAboutConflicts()
            }
        }
    }

    /// Every game with a save, both ways (Sync now, and when the app opens)
    func syncAll(_ apps: [GameApp]) {
        guard isOn, !syncing, let folder = Self.resolveFolder() else { return }
        let items = apps.compactMap { item(for: $0) }
        guard !items.isEmpty else { return }
        syncing = true
        status = "Syncing \(items.count) save\(items.count == 1 ? "" : "s")…"
        postponed = []
        Self.queue.async {
            let results = items.map { ($0, CloudSync.sync($0, root: folder, gate: CloudGate())) }
            DispatchQueue.main.async {
                self.finished(results)
                self.askAboutConflicts()
            }
        }
    }

    // MARK: Choosing between two saves

    /// Asks about the saves that wait for a choice, one after the other. Not while a game runs.
    private func askAboutConflicts() {
        // (the library or a sheet may still be moving into place)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.8) {
            guard !self.asking, !CloudGate.isAnyRunning,
                  let next = self.conflicts.first(where: { !self.postponed.contains($0.key) }) else { return }
            self.choose(for: next) { self.askAboutConflicts() }
        }
    }

    /// Asks about one save and does what the player picked
    func choose(for conflict: CloudConflict, then: @escaping () -> Void = {}) {
        ask(conflict) { choice in
            guard choice != .ask else {
                then()
                return
            }
            self.resolve(conflict, choice, gate: CloudGate(), then: then)
        }
    }

    /// The question itself. `.ask` as the answer: decide later (or nothing to show it on), both saves stay
    private func ask(_ conflict: CloudConflict, then: @escaping (CloudChoice) -> Void) {
        guard !asking, let presenter = N3DSLauncher.topController(), !presenter.isBeingDismissed else {
            postponed.insert(conflict.key)
            then(.ask)
            return
        }
        asking = true
        let answer = { (choice: CloudChoice) in
            self.asking = false
            if choice == .ask { self.postponed.insert(conflict.key) }
            then(choice)
        }
        let alert = UIAlertController(title: String(format: L("Which %@ save do you want to keep?"), conflict.item.title),
                                      message: Self.describe(conflict), preferredStyle: .alert)
        alert.addAction(UIAlertAction(title: L("Keep this device's save"), style: .default) { _ in answer(.keepDevice) })
        if conflict.reason != .cloudIncomplete {
            alert.addAction(UIAlertAction(title: L("Use the cloud save"), style: .default) { _ in answer(.useCloud) })
        }
        alert.addAction(UIAlertAction(title: L("Decide later"), style: .cancel) { _ in answer(.ask) })
        presenter.present(alert, animated: true)
    }

    private func resolve(_ conflict: CloudConflict, _ choice: CloudChoice, gate: CloudGate, then: @escaping () -> Void) {
        guard let folder = Self.resolveFolder() else {
            then()
            return
        }
        let item = conflict.item
        syncing = true
        status = "Syncing the save of \(item.title)…"
        Self.queue.async {
            let result = CloudSync.sync(item, root: folder, gate: gate, choice: choice)
            DispatchQueue.main.async {
                // failed: it stays listed in Settings, but isn't asked in a loop
                if case .failed = result { self.postponed.insert(conflict.key) }
                self.finished([(item, result)])
                then()
            }
        }
    }

    static func describe(_ conflict: CloudConflict) -> String {
        let why: String
        switch conflict.reason {
        case .bothChanged: why = L("The save on this device and the one in the cloud are different.")
        case .cloudHasMore: why = L("The cloud save has more in it than the one on this device.")
        case .deviceHasMore: why = L("The save on this device has more in it than the one in the cloud.")
        case .cloudIncomplete: why = L("The cloud save isn't complete on this device yet. If it's still downloading, decide later.")
        }
        return why + "\n\n" + L("This device") + ": " + describe(conflict.local) + "\n" + L("Cloud") + ": " + describe(conflict.cloud)
            + "\n\n" + L("The other one is kept as a backup.")
    }

    static func describe(_ save: SaveSummary) -> String {
        guard !save.isEmpty else { return L("empty") }
        let size = ByteCountFormatter.string(fromByteCount: save.bytes, countStyle: .file)
        let date = Date(timeIntervalSince1970: save.newest).formatted(date: .abbreviated, time: .shortened)
        return "\(size), \(save.files.count) " + (save.files.count == 1 ? L("file") : L("files")) + ", \(date)"
    }

    private func finished(_ results: [(CloudSaveItem, CloudSyncResult)]) {
        syncing = false
        var up = 0, down = 0, kept: [String] = [], errors: [String] = []
        for (item, result) in results {
            let title = item.title
            let key = "\(item.system)/\(item.id)"
            if case .failed = result {} else { conflicts.removeAll { $0.key == key } }
            switch result {
            case .uploaded: up += 1
            case .downloaded: down += 1
            case .conflict(let conflict):
                conflicts.append(conflict)
                kept.append("\(title): the two saves differ, nothing was replaced. Choose one in Settings › Cloud saves "
                    + "(this device: \(Self.describe(conflict.local)); cloud: \(Self.describe(conflict.cloud)))")
            case .failed(let why): errors.append("\(title): \(why)")
            case .nothing: break
            }
        }
        var parts: [String] = []
        if up > 0 { parts.append("\(up) uploaded") }
        if down > 0 { parts.append("\(down) downloaded") }
        status = (parts.isEmpty ? "Up to date" : parts.joined(separator: ", ")) + (kept.isEmpty ? "" : "\n" + kept.joined(separator: "\n"))
            + (errors.isEmpty ? "" : "\n" + errors.joined(separator: "\n"))
        if errors.isEmpty {
            lastSync = Date()
            UserDefaults.standard.set(lastSync, forKey: "v3k.cloud.lastSync")
        }
        for line in kept + errors { v3k_log_ui("Cloud saves: \(line)") }
    }

    nonisolated static func recordKey(_ item: CloudSaveItem, _ field: String) -> String {
        "v3k.cloud.rec.\(item.system).\(item.id).\(field)"
    }
}

/// Lets a download know the game has started without it (too slow): nothing is put in place then.
/// Also knows which game is running, so no sync (Sync now, the one at startup) touches its save.
final class CloudGate: @unchecked Sendable {
    private let lock = NSLock()
    private var closed = false
    func close() { lock.lock(); closed = true; lock.unlock() }
    var isOpen: Bool { lock.lock(); defer { lock.unlock() }; return !closed }

    private static let runningLock = NSLock()
    nonisolated(unsafe) private static var running: String?
    static func setRunning(_ item: CloudSaveItem?) {
        runningLock.lock()
        running = item.map { "\($0.system)/\($0.id)" }
        runningLock.unlock()
    }
    static var isAnyRunning: Bool {
        runningLock.lock()
        defer { runningLock.unlock() }
        return running != nil
    }
    static func isRunning(_ item: CloudSaveItem) -> Bool {
        runningLock.lock()
        defer { runningLock.unlock() }
        return running == "\(item.system)/\(item.id)"
    }
}

/// The copying, on CloudSaves.queue
enum CloudSync {
    private struct Manifest: Codable {
        var modified: Double
        var device: String
        var title: String
        var files: Int
    }

    private static let junk: Set<String> = [".DS_Store", "Thumbs.db", "desktop.ini"]

    static func sync(_ item: CloudSaveItem, root: URL, gate: CloudGate, choice: CloudChoice = .ask) -> CloudSyncResult {
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        let fm = FileManager.default
        let systemFolder = root.appendingPathComponent(item.system, isDirectory: true)
        let cloudFolder = systemFolder.appendingPathComponent(item.id, isDirectory: true)
        let manifestURL = systemFolder.appendingPathComponent(item.id + ".hinoki.json")
        do {
            try fm.createDirectory(at: systemFolder, withIntermediateDirectories: true)
        } catch {
            return .failed("the cloud folder can't be written (\(error.localizedDescription))")
        }

        let local = summary(of: item.local)
        let cloud = summary(of: cloudFolder)
        let manifest = readManifest(manifestURL)
        // A cloud save whose manifest is missing (not downloaded yet, deleted) is still a save: its files' date counts
        let cloudStamp = manifest?.modified ?? (cloud.isEmpty ? nil : cloud.newest)
        // iCloud brings files one by one: a save with some of them missing is never used, nor written over unasked
        let cloudIncomplete = manifest.map { cloud.files.count < $0.files } ?? false

        let defaults = UserDefaults.standard
        let lastLocal = defaults.object(forKey: CloudSaves.recordKey(item, "local")) as? Double
        let lastSignature = defaults.string(forKey: CloudSaves.recordKey(item, "signature"))
        let lastCloud = defaults.object(forKey: CloudSaves.recordKey(item, "cloud")) as? Double

        // Any difference counts, an older date too: a save put back by hand keeps its old dates
        let localChanged = !local.isEmpty
            && (lastLocal.map { abs(local.newest - $0) > 1 } ?? true || lastSignature.map { $0 != local.signature } ?? false)
        let cloudChanged = cloudStamp.map { stamp in lastCloud.map { stamp > $0 + 0.5 } ?? true } ?? false

        let upload = { () -> CloudSyncResult in
            guard !local.isEmpty else { return .failed("there is no save on this device") }
            guard !CloudGate.isRunning(item) else { return .nothing }
            if let problem = uploadFolder(item.local, to: cloudFolder) { return .failed(problem) }
            let manifest = Manifest(modified: local.newest, device: item.device, title: item.title, files: local.files.count)
            if let problem = writeManifest(manifest, to: manifestURL) { return .failed(problem) }
            record(item, local: local, cloud: local.newest)
            return .uploaded
        }
        let download = { () -> CloudSyncResult in
            guard !cloudIncomplete else { return .failed("the cloud save isn't complete on this device yet, try again in a moment") }
            if let problem = downloadFolder(cloudFolder, to: item.local, item: item, expected: cloud.files.count, gate: gate) { return .failed(problem) }
            record(item, local: summary(of: item.local), cloud: cloudStamp ?? cloud.newest)
            return .downloaded
        }
        let conflict = { (reason: CloudConflict.Reason) -> CloudSyncResult in
            .conflict(CloudConflict(item: item, reason: cloudIncomplete ? .cloudIncomplete : reason, local: local, cloud: cloud))
        }

        switch choice {
        case .keepDevice: return upload()
        case .useCloud: return download()
        case .ask: break
        }

        switch (localChanged, cloudChanged) {
        case (true, true):
            // both changed since the last sync, or the first sync with saves on both sides
            if !cloudIncomplete && sameContents(item.local, local, cloudFolder, cloud) {
                record(item, local: local, cloud: cloudStamp ?? cloud.newest)
                return .nothing
            }
            if cloud.losesProgress(to: local) { return conflict(.cloudHasMore) }
            return conflict(local.losesProgress(to: cloud) ? .deviceHasMore : .bothChanged)
        case (true, false):
            if cloudIncomplete || cloud.losesProgress(to: local) { return conflict(.cloudHasMore) }
            return upload()
        case (false, true):
            // (nothing on this device: the plain "get my saves on a new phone")
            if !local.isEmpty && !cloudIncomplete && local.losesProgress(to: cloud) { return conflict(.deviceHasMore) }
            return download()
        case (false, false):
            return .nothing
        }
    }

    private static func record(_ item: CloudSaveItem, local: SaveSummary, cloud: Double) {
        let defaults = UserDefaults.standard
        defaults.set(local.newest, forKey: CloudSaves.recordKey(item, "local"))
        defaults.set(local.signature, forKey: CloudSaves.recordKey(item, "signature"))
        defaults.set(cloud, forKey: CloudSaves.recordKey(item, "cloud"))
        defaults.set(Date().timeIntervalSince1970, forKey: CloudSaves.recordKey(item, "at"))
    }

    /// The files of a save folder with their sizes, and the latest change to any of them
    static func summary(of folder: URL) -> SaveSummary {
        var result = SaveSummary()
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey, .fileSizeKey]
        guard let files = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: keys) else { return result }
        for case let file as URL in files where !junk.contains(file.lastPathComponent) {
            guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true else { continue }
            var parts = Array(file.pathComponents.suffix(files.level))
            var size = Int64(values.fileSize ?? -1)
            // iCloud's placeholder for a file that isn't on this device yet: ".save.dat.icloud" stands for "save.dat"
            if let name = parts.last, name.hasPrefix("."), name.hasSuffix(".icloud") {
                parts[parts.count - 1] = String(name.dropFirst().dropLast(".icloud".count))
                size = -1
            }
            result.files[parts.joined(separator: "/")] = size
            if let date = values.contentModificationDate { result.newest = max(result.newest, date.timeIntervalSince1970) }
        }
        return result
    }

    /// The same files with the same bytes. Sizes aren't enough: many games' saves always have the same size
    private static func sameContents(_ a: URL, _ aSummary: SaveSummary, _ b: URL, _ bSummary: SaveSummary) -> Bool {
        guard aSummary.files == bSummary.files else { return false }
        for name in aSummary.files.keys {
            var same = false
            var coordinationError: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: b.appendingPathComponent(name), options: [], error: &coordinationError) { readable in
                same = FileManager.default.contentsEqual(atPath: a.appendingPathComponent(name).path, andPath: readable.path)
            }
            guard same else { return false }
        }
        return true
    }

    private static func readManifest(_ url: URL) -> Manifest? {
        // (a coordinated read downloads it from iCloud first if it isn't on this device yet)
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        var data: Data?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            data = try? Data(contentsOf: readable)
        }
        guard let data else { return nil }
        return try? JSONDecoder().decode(Manifest.self, from: data)
    }

    private static func writeManifest(_ manifest: Manifest, to url: URL) -> String? {
        guard let data = try? JSONEncoder().encode(manifest) else { return "the manifest could not be written" }
        var problem: String?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { writable in
            do { try data.write(to: writable, options: .atomic) } catch { problem = error.localizedDescription }
        }
        return problem ?? coordinationError?.localizedDescription
    }

    /// This device's save into the cloud folder. It's copied next to the old one first, so a failed copy
    /// changes nothing; the old one then moves to Backups/<ID>/<date>.
    private static func uploadFolder(_ local: URL, to cloud: URL) -> String? {
        let fm = FileManager.default
        let system = cloud.deletingLastPathComponent()
        let staging = system.appendingPathComponent(cloud.lastPathComponent + ".uploading", isDirectory: true)
        let backups = system.appendingPathComponent("Backups", isDirectory: true).appendingPathComponent(cloud.lastPathComponent, isDirectory: true)
        var problem: String?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: cloud, options: .forReplacing, error: &coordinationError) { target in
            do {
                try? fm.removeItem(at: staging)
                try fm.copyItem(at: local, to: staging)
                for junkFile in junk { try? fm.removeItem(at: staging.appendingPathComponent(junkFile)) }
                var backup: URL?
                if fm.fileExists(atPath: target.path) {
                    try fm.createDirectory(at: backups, withIntermediateDirectories: true)
                    let destination = freeName(in: backups)
                    try fm.moveItem(at: target, to: destination)
                    backup = destination
                }
                do {
                    try fm.moveItem(at: staging, to: target)
                } catch {
                    if let backup { try? fm.moveItem(at: backup, to: target) }
                    throw error
                }
                pruneBackups(in: backups)
            } catch {
                try? fm.removeItem(at: staging)
                problem = "upload failed (\(error.localizedDescription))"
            }
        }
        return problem ?? coordinationError.map { "upload failed (\($0.localizedDescription))" }
    }

    /// "<prefix><date>", with a number when two are made within a second
    private static func freeName(in folder: URL, prefix: String = "") -> URL {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX") // sorts by name whatever the device's calendar
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let name = prefix + formatter.string(from: Date())
        var url = folder.appendingPathComponent(name, isDirectory: true)
        var number = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(name) \(number)", isDirectory: true)
            number += 1
        }
        return url
    }

    /// Keeps the last 10 backups, and the biggest one however old it is: most likely the one with the progress
    private static func pruneBackups(in folder: URL) {
        let fm = FileManager.default
        let names = ((try? fm.contentsOfDirectory(atPath: folder.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
        guard names.count > 10 else { return }
        let sizes = Dictionary(uniqueKeysWithValues: names.map { ($0, summary(of: folder.appendingPathComponent($0)).bytes) })
        let most = sizes.values.max() ?? 0
        let biggest = names.last { sizes[$0] == most } // the latest of them
        for name in names.dropLast(10) where name != biggest {
            try? fm.removeItem(at: folder.appendingPathComponent(name))
        }
    }

    /// The cloud's save onto this device. Files not downloaded yet are fetched first; this device's save
    /// goes to Save Backups before it is replaced.
    private static func downloadFolder(_ cloud: URL, to local: URL, item: CloudSaveItem, expected: Int, gate: CloudGate) -> String? {
        let title = item.title
        let fm = FileManager.default
        try? fm.startDownloadingUbiquitousItem(at: cloud)
        let staging = local.deletingLastPathComponent().appendingPathComponent(local.lastPathComponent + ".cloud-incoming", isDirectory: true)
        try? fm.removeItem(at: staging)
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            return "the save folder can't be written (\(error.localizedDescription))"
        }
        defer { try? fm.removeItem(at: staging) }

        guard let files = fm.enumerator(at: cloud, includingPropertiesForKeys: [.isRegularFileKey, .isDirectoryKey], options: []) else {
            return "the cloud save can't be read"
        }
        var copied = 0
        for case let file as URL in files {
            var name = file.lastPathComponent
            var source = file
            // iCloud placeholders of files not downloaded yet: ".save.dat.icloud" stands for "save.dat"
            if name.hasPrefix("."), name.hasSuffix(".icloud") {
                name = String(name.dropFirst().dropLast(".icloud".count))
                source = file.deletingLastPathComponent().appendingPathComponent(name)
                try? fm.startDownloadingUbiquitousItem(at: source)
            } else if junk.contains(name) || (try? file.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                continue
            }
            let relative = String(source.path.dropFirst(cloud.path.count)).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let destination = staging.appendingPathComponent(relative)
            var problem: String?
            var coordinationError: NSError?
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
                do {
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? fm.removeItem(at: destination)
                    try fm.copyItem(at: readable, to: destination)
                } catch {
                    problem = error.localizedDescription
                }
            }
            if let failure = problem ?? coordinationError?.localizedDescription {
                return "download failed (\(failure))"
            }
            copied += 1
        }
        guard copied > 0 else { return "the cloud save is empty" }
        guard copied >= expected else { return "the cloud save isn't complete on this device yet, try again in a moment" }
        // started without it (too slow), or the game is running: never swap a save under a running game
        guard gate.isOpen, !CloudGate.isRunning(item) else { return "the game started before the download finished" }

        if fm.fileExists(atPath: local.path), let contents = try? fm.contentsOfDirectory(atPath: local.path), !contents.isEmpty {
            let backups = URL(fileURLWithPath: NSSearchPathForDirectoriesInDomains(.documentDirectory, .userDomainMask, true)[0])
                .appendingPathComponent("Save Backups", isDirectory: true)
            let safeTitle = title.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: " ")
            let backup = freeName(in: backups, prefix: "\(safeTitle) (\(local.lastPathComponent)) before cloud download ")
            do {
                try fm.createDirectory(at: backups, withIntermediateDirectories: true)
                try fm.copyItem(at: local, to: backup)
            } catch {
                return "this device's save couldn't be backed up, so it was kept (\(error.localizedDescription))"
            }
        }
        do {
            try fm.createDirectory(at: local.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fm.fileExists(atPath: local.path) { try fm.removeItem(at: local) }
            try fm.moveItem(at: staging, to: local)
        } catch {
            return "the save couldn't be put in place (\(error.localizedDescription))"
        }
        return nil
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

    var body: some View {
        Form {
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
                Text("Pick (or make) a folder such as iCloud Drive › Hinoki Saves. PS Vita and 3DS saves are copied there and iCloud keeps them on all your devices: on another iPhone or iPad, pick the same folder in Hinoki. A save is downloaded before its game starts and uploaded when you quit. If both changed, or one would replace a save that has more in it, Hinoki asks you first. A replaced save is always kept (Save Backups on this device, or Backups in the folder).\n\nHinoki is sideloaded, so it can't use Apple's private iCloud storage; a folder in iCloud Drive works the same way. Any cloud folder the Files app shows (Google Drive, OneDrive, Dropbox) works too.")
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

            if !cloud.conflicts.isEmpty {
                Section {
                    ForEach(cloud.conflicts, id: \.key) { conflict in
                        Button {
                            cloud.choose(for: conflict)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Label(conflict.item.title, systemImage: "exclamationmark.triangle.fill")
                                Text(L("This device") + ": " + CloudSaves.describe(conflict.local))
                                    .font(.caption).foregroundStyle(.secondary)
                                Text(L("Cloud") + ": " + CloudSaves.describe(conflict.cloud))
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .disabled(cloud.syncing)
                    }
                } header: {
                    Text("Choose a save")
                } footer: {
                    Text("These saves differ on this device and in the cloud. Neither is changed until you choose.")
                }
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
                Section("Games") {
                    ForEach(model.apps.filter { cloud.item(for: $0) != nil }) { app in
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
            }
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
