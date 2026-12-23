// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Cloud saves: what is copied where, and when the player is asked. No screens here, so the Mac test
// (.ci/tests/cloud_saves.swift) runs this file as it is, with two pretend devices and one folder.
//
// The rules:
//   - A save is only replaced without asking when its new version is known to follow from it: this device has
//     synced the game before and only one side has changed since.
//   - Everything else is the player's choice. A first sync with different saves on both sides (a new phone where
//     the game was already opened), changes on both sides, or a save that would be replaced by one with less in it.
//   - Whatever is replaced is kept: "Older saves" in the cloud folder, "Save Backups" on the device.
//   - A cloud save that can't be read, or whose files haven't all arrived, is never written over.

import CryptoKit
import Foundation

struct CloudSaveItem: Sendable {
    let system: String // "PS Vita" or "3DS"
    let id: String // folder name in the cloud: the Vita save ID or the 3DS title ID
    let title: String
    let local: URL
    let device: String // this device's name, written in the manifest
}

/// What is known about a save: written beside it in the cloud folder, worked out for the one on this device
struct SaveInfo: Codable, Equatable, Sendable {
    var modified: Double
    var device: String
    var title: String
    var files: Int
    // (not in the files of Hinoki 2)
    var bytes: Int64?
    var digest: String?
    var sizes: [String: Int64]?
}

/// How a sync left this device: the state both sides had in common then
struct SyncRecord: Equatable, Sendable {
    var local: Double // 0: the player started over here
    var cloud: Double
    var digest: String?
}

enum CloudCopy: Equatable, Sendable {
    case none
    case ready(SaveInfo)
    case notArrived // it's there, but can't be read (yet)
}

/// Why the player has to say which save to keep
enum CloudChoiceReason: Equatable, Sendable {
    case firstSync, bothChanged, holdsLess, deletedHere
}

struct CloudQuestion: Identifiable, Sendable {
    let item: CloudSaveItem
    let reason: CloudChoiceReason
    let here: SaveInfo?
    let cloud: SaveInfo
    var id: String { "\(item.system)/\(item.id)" }
}

enum CloudAnswer: Sendable { case cloud, device, startOver }

enum CloudSyncResult: Sendable {
    case nothing, uploaded, downloaded
    case asks(CloudQuestion)
    case failed(String)
}

enum CloudStep: Equatable {
    case nothing, remember, upload, download, wait
    case ask(CloudChoiceReason)
}

/// A save that was replaced and kept
struct OlderSave: Identifiable, Sendable {
    let folder: URL
    let date: Date?
    let place: String // the device it came from, or where it is kept
    let bytes: Int64?
    var id: String { folder.path }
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
    static func isRunning(_ item: CloudSaveItem) -> Bool {
        runningLock.lock()
        defer { runningLock.unlock() }
        return running == "\(item.system)/\(item.id)"
    }
}

// MARK: - The decision

enum CloudRules {
    /// `same`: whether both sides hold the same files (asked only where it matters, it reads them)
    static func step(here: SaveInfo?, cloud: CloudCopy, record: SyncRecord?, atLaunch: Bool, same: () -> Bool) -> CloudStep {
        guard case .ready(let there) = cloud else {
            if cloud == .notArrived { return .wait }
            return here == nil ? .nothing : .upload
        }
        let cloudChanged = record.map { abs(there.modified - $0.cloud) > 0.5 } ?? true
        guard let here else {
            guard let record else { return .download }
            if cloudChanged { return .download }
            // it was here at the last sync: deleted since, maybe on purpose
            return atLaunch && record.local != 0 ? .ask(.deletedHere) : .nothing
        }
        guard let record else { return same() ? .remember : .ask(.firstSync) }
        // (either way: an imported save can be older than the one it replaced)
        let hereChanged = abs(here.modified - record.local) > 1
        switch (hereChanged, cloudChanged) {
        case (true, true):
            return same() ? .remember : .ask(.bothChanged)
        case (true, false):
            if same() { return .remember }
            return record.local != 0 && holdsLess(here, than: there) ? .ask(.holdsLess) : .upload
        case (false, true):
            if same() { return .remember }
            return holdsLess(there, than: here) ? .ask(.holdsLess) : .download
        case (false, false):
            return .nothing
        }
    }

    /// Would the first save, in the place of the second, lose something? Fewer files, less than half the data, or a
    /// file cut to less than half: a new game, or a broken save. (From MrBouza's pull request 23)
    static func holdsLess(_ a: SaveInfo, than b: SaveInfo) -> Bool {
        if a.files < b.files { return true }
        if let small = a.bytes, let large = b.bytes, small * 2 < large { return true }
        guard let now = a.sizes, let before = b.sizes else { return false }
        return before.contains { name, size in size >= 4096 && (now[name].map { $0 * 2 < size } ?? false) }
    }

    /// The older saves that can go: all but the ten newest, the largest and those the player decided against
    static func expired(_ saves: [(name: String, bytes: Int64)]) -> [String] {
        let automatic = saves.filter { !$0.name.hasSuffix(keptMark) }.sorted { $0.name > $1.name }
        let largest = automatic.max { $0.bytes < $1.bytes }?.name
        return automatic.dropFirst(10).map(\.name).filter { $0 != largest }
    }

    static let keptMark = " (kept)"
}

// MARK: - The copying (on CloudSaves.queue)

struct CloudSync {
    let root: URL
    let defaults: UserDefaults
    let backups: URL // Save Backups on this device

    static let olderFolder = "Older saves"
    private static let junk: Set<String> = [".DS_Store", "Thumbs.db", "desktop.ini"]

    /// Compares, and does what is safe. What isn't comes back as a question.
    func sync(_ item: CloudSaveItem, gate: CloudGate, atLaunch: Bool = false) -> CloudSyncResult {
        inside {
            if let problem = prepare(item) { return .failed(problem) }
            let here = Self.info(of: item)
            let cloud = cloudCopy(item)
            let record = Self.record(item, defaults)
            var digest: String?
            let step = CloudRules.step(here: here, cloud: cloud, record: record, atLaunch: atLaunch) {
                guard case .ready(let there) = cloud, let here else { return false }
                digest = Self.digest(of: item.local)
                guard digest != nil else { return false }
                if let known = there.digest { return known == digest }
                return there.files == here.files && cloudDigest(item) == digest
            }
            switch step {
            case .nothing:
                return .nothing
            case .wait:
                return .failed(L("its cloud save hasn't arrived on this device yet. Nothing was changed."))
            case .remember:
                if let here, case .ready(let there) = cloud { remember(item, SyncRecord(local: here.modified, cloud: there.modified, digest: digest)) }
                return .nothing
            case .upload:
                return upload(item, kept: false)
            case .download:
                guard case .ready(let there) = cloud else { return .nothing }
                return download(item, there, gate: gate)
            case .ask(let reason):
                guard case .ready(let there) = cloud else { return .nothing }
                return .asks(CloudQuestion(item: item, reason: reason, here: here, cloud: there))
            }
        }
    }

    /// The player has chosen
    func answer(_ question: CloudQuestion, _ answer: CloudAnswer, gate: CloudGate) -> CloudSyncResult {
        let item = question.item
        return inside {
            if let problem = prepare(item) { return .failed(problem) }
            switch answer {
            case .device:
                return upload(item, kept: true)
            case .cloud:
                guard case .ready(let there) = cloudCopy(item) else {
                    return .failed(L("its cloud save hasn't arrived on this device yet. Nothing was changed."))
                }
                return download(item, there, gate: gate)
            case .startOver:
                remember(item, SyncRecord(local: 0, cloud: question.cloud.modified, digest: nil))
                return .nothing
            }
        }
    }

    /// What was replaced and can be had back, newest first
    func olderSaves(_ item: CloudSaveItem) -> [OlderSave] {
        inside {
            var saves: [OlderSave] = []
            for name in Self.names(in: older(item)) where !name.hasSuffix(".hinoki.json") {
                let info = Self.readInfo(older(item).appendingPathComponent(name + ".hinoki.json"))
                saves.append(OlderSave(folder: older(item).appendingPathComponent(name, isDirectory: true), date: info.map { Date(timeIntervalSince1970: $0.modified) } ?? Self.date(from: name),
                                       place: info?.device ?? L("Cloud folder"), bytes: info?.bytes))
            }
            // (Hinoki 2 kept one, beside the save)
            let previous = folder(item).deletingLastPathComponent().appendingPathComponent(item.id + ".previous", isDirectory: true)
            if let info = Self.info(of: previous, device: "", title: item.title) {
                saves.append(OlderSave(folder: previous, date: Date(timeIntervalSince1970: info.modified), place: L("Cloud folder"), bytes: info.bytes))
            }
            for name in Self.names(in: backups) where name.contains("(\(item.id))") || name.hasPrefix("3DS \(item.id) ") || (item.system == "3DS" && name.hasPrefix("\(Self.safe(item.title)) (data)")) {
                let url = backups.appendingPathComponent(name, isDirectory: true)
                guard let info = Self.info(of: url, device: "", title: item.title) else { continue }
                saves.append(OlderSave(folder: url, date: Date(timeIntervalSince1970: info.modified), place: L("This device"), bytes: info.bytes))
            }
            return saves.sorted { ($0.date ?? .distantPast) > ($1.date ?? .distantPast) }
        }
    }

    /// An older save becomes the save again, here and in the cloud. What it replaces is kept like everything else.
    func restore(_ save: OlderSave, for item: CloudSaveItem) -> CloudSyncResult {
        inside {
            if let problem = prepare(item) { return .failed(problem) }
            if let problem = fetch(save.folder, expecting: nil, to: item, gate: CloudGate()) { return .failed(problem) }
            return upload(item, kept: true)
        }
    }

    // MARK: Up

    private func upload(_ item: CloudSaveItem, kept: Bool) -> CloudSyncResult {
        guard let info = Self.info(of: item), !CloudGate.isRunning(item) else { return .nothing }
        let fm = FileManager.default
        // A copy first, and only a complete one goes up
        let staging = fm.temporaryDirectory.appendingPathComponent("cloud-upload-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.copyItem(at: item.local, to: staging)
        } catch {
            return .failed(String(format: L("upload failed (%@)"), error.localizedDescription))
        }
        guard let digest = Self.digest(of: staging), digest == Self.digest(of: item.local) else {
            return .failed(String(format: L("upload failed (%@)"), L("the save changed meanwhile")))
        }
        let target = folder(item)
        let replaced = Self.readInfo(manifestURL(item))
        var set: URL?
        var problem: String?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: target, options: .forReplacing, error: &coordinationError) { target in
            do {
                if fm.fileExists(atPath: target.path) { set = try setAside(target, replaced, item: item, kept: kept) }
                try fm.copyItem(at: staging, to: target)
            } catch {
                // back to how it was
                if let set {
                    try? fm.removeItem(at: target)
                    try? fm.moveItem(at: set, to: target)
                }
                problem = error.localizedDescription
            }
        }
        if let problem = problem ?? coordinationError?.localizedDescription {
            return .failed(String(format: L("upload failed (%@)"), problem))
        }
        if let set, let replaced { _ = Self.write(replaced, to: older(item).appendingPathComponent(set.lastPathComponent + ".hinoki.json")) }
        var manifest = info
        manifest.digest = digest
        if let problem = Self.write(manifest, to: manifestURL(item)) {
            return .failed(String(format: L("upload failed (%@)"), problem))
        }
        remember(item, SyncRecord(local: info.modified, cloud: info.modified, digest: digest))
        dropExpired(item)
        return .uploaded
    }

    /// The cloud's save moves to Older saves
    private func setAside(_ current: URL, _ info: SaveInfo?, item: CloudSaveItem, kept: Bool) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: older(item), withIntermediateDirectories: true)
        let name = Self.stamp() + " " + Self.safe(info?.device ?? "cloud")
        var place = older(item).appendingPathComponent(name + (kept ? CloudRules.keptMark : ""), isDirectory: true)
        var count = 2
        while fm.fileExists(atPath: place.path) {
            place = older(item).appendingPathComponent("\(name) \(count)" + (kept ? CloudRules.keptMark : ""), isDirectory: true)
            count += 1
        }
        try fm.moveItem(at: current, to: place)
        return place
    }

    private func dropExpired(_ item: CloudSaveItem) {
        let folder = older(item)
        let saves = Self.names(in: folder).filter { !$0.hasSuffix(".hinoki.json") }.map { name in
            (name: name, bytes: Self.readInfo(folder.appendingPathComponent(name + ".hinoki.json"))?.bytes ?? 0)
        }
        for name in CloudRules.expired(saves) {
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name))
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(name + ".hinoki.json"))
        }
    }

    // MARK: Down

    private func download(_ item: CloudSaveItem, _ there: SaveInfo, gate: CloudGate) -> CloudSyncResult {
        if let problem = fetch(folder(item), expecting: there, to: item, gate: gate) { return .failed(problem) }
        remember(item, SyncRecord(local: Self.info(of: item)?.modified ?? there.modified, cloud: there.modified, digest: there.digest ?? Self.digest(of: item.local)))
        return .downloaded
    }

    /// A save from the cloud (or from Save Backups) onto this device. Complete, or not at all; the one here goes
    /// to Save Backups first.
    private func fetch(_ cloud: URL, expecting: SaveInfo?, to item: CloudSaveItem, gate: CloudGate) -> String? {
        let fm = FileManager.default
        let local = item.local
        try? fm.startDownloadingUbiquitousItem(at: cloud)
        let staging = local.deletingLastPathComponent().appendingPathComponent(local.lastPathComponent + ".cloud-incoming", isDirectory: true)
        try? fm.removeItem(at: staging)
        defer { try? fm.removeItem(at: staging) }
        do {
            try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        } catch {
            return String(format: L("the save folder can't be written (%@)"), error.localizedDescription)
        }
        guard let found = Self.contents(of: cloud) else { return L("the cloud save can't be read") }
        for folder in found.folders { try? fm.createDirectory(at: staging.appendingPathComponent(folder), withIntermediateDirectories: true) }
        for (relative, source) in found.files {
            let destination = staging.appendingPathComponent(relative)
            var problem: String?
            var coordinationError: NSError?
            // (a coordinated read brings the file from the cloud first)
            NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: source, options: [], error: &coordinationError) { readable in
                do {
                    try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try fm.copyItem(at: readable, to: destination)
                } catch {
                    problem = error.localizedDescription
                }
            }
            if let failure = problem ?? coordinationError?.localizedDescription {
                return String(format: L("download failed (%@)"), failure)
            }
        }
        guard !found.files.isEmpty else { return L("the cloud save is empty") }
        // The info file can arrive before the save it describes
        if let expecting, found.files.count < expecting.files || (expecting.digest != nil && expecting.digest != Self.digest(of: staging)) {
            return L("its cloud save hasn't arrived on this device yet. Nothing was changed.")
        }
        // started without it (too slow), or the game is running: never swap a save under a running game
        guard gate.isOpen, !CloudGate.isRunning(item) else { return L("the game started before the download finished") }
        return SaveSwap.replace(local, with: staging, keeping: backups, as: "\(Self.safe(item.title)) (\(item.id)) before cloud download \(Self.stamp())")
    }

    // MARK: The folder

    private func inside<T>(_ body: () -> T) -> T {
        let access = root.startAccessingSecurityScopedResource()
        defer { if access { root.stopAccessingSecurityScopedResource() } }
        return body()
    }

    private func folder(_ item: CloudSaveItem) -> URL {
        root.appendingPathComponent(item.system, isDirectory: true).appendingPathComponent(item.id, isDirectory: true)
    }

    private func manifestURL(_ item: CloudSaveItem) -> URL {
        root.appendingPathComponent(item.system, isDirectory: true).appendingPathComponent(item.id + ".hinoki.json")
    }

    private func older(_ item: CloudSaveItem) -> URL {
        root.appendingPathComponent(Self.olderFolder, isDirectory: true).appendingPathComponent(item.system, isDirectory: true)
            .appendingPathComponent(item.id, isDirectory: true)
    }

    private func prepare(_ item: CloudSaveItem) -> String? {
        // (looked at first: on a new device iCloud lists a folder only when it is read, and one made meanwhile
        // would end up beside it)
        _ = Self.names(in: root)
        SaveSwap.recover(item.local)
        do {
            try FileManager.default.createDirectory(at: root.appendingPathComponent(item.system, isDirectory: true), withIntermediateDirectories: true)
            return nil
        } catch {
            return String(format: L("the cloud folder can't be written (%@)"), error.localizedDescription)
        }
    }

    private func cloudCopy(_ item: CloudSaveItem) -> CloudCopy {
        let manifest = manifestURL(item)
        if var info = Self.readInfo(manifest) {
            // (Hinoki 2 didn't note the size)
            if info.bytes == nil, let found = Self.info(of: folder(item), device: "", title: ""), found.files == info.files, let bytes = found.bytes, bytes > 0 {
                info.bytes = bytes
                info.sizes = found.sizes
            }
            return .ready(info)
        }
        let names = Self.names(in: manifest.deletingLastPathComponent())
        if names.contains(manifest.lastPathComponent) { return .notArrived }
        guard names.contains(item.id) else { return .none }
        // A save without its info file: a copy made by hand, or the file is still on its way. The player decides.
        guard let info = Self.info(of: folder(item), device: "?", title: item.title) else { return .notArrived }
        return .ready(info)
    }

    private func cloudDigest(_ item: CloudSaveItem) -> String? {
        try? FileManager.default.startDownloadingUbiquitousItem(at: folder(item))
        return Self.digest(of: folder(item))
    }

    /// What a folder holds, the names of files that aren't downloaded yet included
    private static func names(in folder: URL) -> [String] {
        var names: [String] = []
        var coordinationError: NSError?
        guard FileManager.default.fileExists(atPath: folder.path) else { return [] }
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: folder, options: .withoutChanges, error: &coordinationError) { readable in
            names = (try? FileManager.default.contentsOfDirectory(atPath: readable.path)) ?? []
        }
        return names.map { realName($0) }.filter { !junk.contains($0) }
    }

    /// iCloud's placeholder of a file that isn't downloaded yet: ".save.dat.icloud" stands for "save.dat"
    private static func realName(_ name: String) -> String {
        name.hasPrefix(".") && name.hasSuffix(".icloud") ? String(name.dropFirst().dropLast(".icloud".count)) : name
    }

    /// The files of a save by their place in it, and its folders; nil when it can't be read
    private static func contents(of folder: URL) -> (files: [(String, URL)], folders: [String])? {
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isFolder), isFolder.boolValue,
              let found = FileManager.default.enumerator(atPath: folder.path) else { return nil }
        var files: [(String, URL)] = []
        var folders: [String] = []
        for case let path as String in found {
            if found.fileAttributes?[.type] as? FileAttributeType == .typeDirectory {
                folders.append(path)
                continue
            }
            let name = realName((path as NSString).lastPathComponent)
            if junk.contains(name) { continue }
            let relative = ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent(name)
            files.append((relative, folder.appendingPathComponent(relative)))
        }
        return (files.sorted { $0.0 < $1.0 }, folders)
    }

    /// The files that make a save what it is. iCloud never carries some kinds to other devices: those don't count.
    private static func counted(in folder: URL) -> [(String, URL)]? {
        contents(of: folder)?.files.filter { path, _ in
            let name = (path as NSString).lastPathComponent.lowercased()
            return !name.hasSuffix(".tmp") && !name.hasPrefix("~")
        }
    }

    private static func info(of item: CloudSaveItem) -> SaveInfo? {
        info(of: item.local, device: item.device, title: item.title)
    }

    /// nil when there is no save
    static func info(of folder: URL, device: String, title: String) -> SaveInfo? {
        guard let files = counted(in: folder), !files.isEmpty else { return nil }
        var info = SaveInfo(modified: 0, device: device, title: title, files: files.count, bytes: 0, sizes: [:])
        for (path, file) in files {
            let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            info.modified = max(info.modified, values?.contentModificationDate?.timeIntervalSince1970 ?? 0)
            info.bytes = (info.bytes ?? 0) + Int64(values?.fileSize ?? 0)
            info.sizes?[path] = values?.fileSize.map { Int64($0) }
        }
        return info
    }

    /// What the files are called and hold, whatever their dates; nil when one can't be read
    static func digest(of folder: URL) -> String? {
        guard let files = counted(in: folder), !files.isEmpty else { return nil }
        var hash = SHA256()
        // (some clouds change how an accent in a name is written)
        let named = files.map { ($0.0.precomposedStringWithCanonicalMapping, $0.1) }.sorted { $0.0 < $1.0 }
        for (relative, file) in named {
            guard let data = try? Data(contentsOf: file, options: .mappedIfSafe) else { return nil }
            hash.update(data: Data("\(relative)\n\(data.count)\n".utf8))
            hash.update(data: data)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func readInfo(_ url: URL) -> SaveInfo? {
        try? FileManager.default.startDownloadingUbiquitousItem(at: url)
        var data: Data?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(readingItemAt: url, options: [], error: &coordinationError) { readable in
            data = try? Data(contentsOf: readable)
        }
        return data.flatMap { try? JSONDecoder().decode(SaveInfo.self, from: $0) }
    }

    private static func write(_ info: SaveInfo, to url: URL) -> String? {
        var problem: String?
        var coordinationError: NSError?
        NSFileCoordinator(filePresenter: nil).coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { writable in
            do { try JSONEncoder().encode(info).write(to: writable, options: .atomic) } catch { problem = error.localizedDescription }
        }
        return problem ?? coordinationError?.localizedDescription
    }

    // MARK: Names and dates

    private static let stamps: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm.ss"
        return formatter
    }()
    static func stamp() -> String { stamps.string(from: Date()) }
    private static func date(from name: String) -> Date? { stamps.date(from: String(name.prefix(19))) }

    private static func safe(_ text: String) -> String {
        text.components(separatedBy: CharacterSet(charactersIn: "/\\:*?\"<>|")).joined(separator: " ")
    }

    // MARK: What this device remembers

    static let recordPrefix = "v3k.cloud.rec."
    static func recordKey(_ item: CloudSaveItem, _ field: String) -> String { "\(recordPrefix)\(item.system).\(item.id).\(field)" }

    static func record(_ item: CloudSaveItem, _ defaults: UserDefaults) -> SyncRecord? {
        guard let local = defaults.object(forKey: recordKey(item, "local")) as? Double, let cloud = defaults.object(forKey: recordKey(item, "cloud")) as? Double else { return nil }
        return SyncRecord(local: local, cloud: cloud, digest: defaults.string(forKey: recordKey(item, "digest")))
    }

    private func remember(_ item: CloudSaveItem, _ record: SyncRecord) {
        defaults.set(record.local, forKey: Self.recordKey(item, "local"))
        defaults.set(record.cloud, forKey: Self.recordKey(item, "cloud"))
        defaults.set(record.digest, forKey: Self.recordKey(item, "digest"))
        defaults.set(Date().timeIntervalSince1970, forKey: Self.recordKey(item, "at"))
    }
}

/// Puts a save in the place of another one. The old one is copied to a safe place first; without that copy
/// nothing is changed, and if the last step fails the old one comes back.
enum SaveSwap {
    /// Hinoki was closed in the middle of a swap: the save that was here comes back
    static func recover(_ target: URL) {
        let fm = FileManager.default
        let aside = target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + ".replaced", isDirectory: true)
        if !fm.fileExists(atPath: target.path), fm.fileExists(atPath: aside.path) { try? fm.moveItem(at: aside, to: target) }
    }

    static func replace(_ target: URL, with incoming: URL, keeping backups: URL, as name: String) -> String? {
        let fm = FileManager.default
        let aside = target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + ".replaced", isDirectory: true)
        recover(target)
        let there = fm.fileExists(atPath: target.path)
        if there, let contents = try? fm.contentsOfDirectory(atPath: target.path), !contents.isEmpty {
            do {
                try fm.createDirectory(at: backups, withIntermediateDirectories: true)
                var backup = backups.appendingPathComponent(name, isDirectory: true)
                var count = 2
                while fm.fileExists(atPath: backup.path) {
                    backup = backups.appendingPathComponent("\(name) \(count)", isDirectory: true)
                    count += 1
                }
                try fm.copyItem(at: target, to: backup)
            } catch {
                return String(format: L("this device's save couldn't be backed up, so it was kept (%@)"), error.localizedDescription)
            }
        }
        do {
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if there {
                try? fm.removeItem(at: aside)
                try fm.moveItem(at: target, to: aside)
            }
            do {
                try fm.moveItem(at: incoming, to: target)
            } catch {
                if there { try? fm.moveItem(at: aside, to: target) }
                throw error
            }
            try? fm.removeItem(at: aside)
            return nil
        } catch {
            return String(format: L("the save couldn't be put in place (%@)"), error.localizedDescription)
        }
    }
}
