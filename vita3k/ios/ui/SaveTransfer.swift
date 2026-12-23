// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Save transfer: every PS Vita and 3DS save in one file, without iCloud or any cloud folder.
//
// Some ways of installing Hinoki (a developer certificate in particular) leave it without the system's
// folder picker, so cloud saves can't be set up at all. This needs neither: the export goes out through
// the share sheet (AirDrop, Messages, Files, any app), and the file comes back in like any import
// (Open in Hinoki, the + menu, or Files › Hinoki › Import). Inside:
//
//   Hinoki Saves/hinoki-saves.json        what it holds and where it came from
//   Hinoki Saves/PS Vita/<title ID>.zip   each Vita save (the same zip as a game's Export save)
//   Hinoki Saves/3DS/<ID>/...             each 3DS save folder
//
// Restoring keeps what it replaces: Vita saves go to Save Backups as usual, 3DS saves to
// Save Backups/3DS <ID> <date>.

import Foundation
import UIKit

enum SaveTransfer {
    private struct Manifest: Codable {
        var format = 1
        var device: String
        var date: Date
        var vita: [String]
        var n3ds: [String]
    }

    /// A save transfer file (by its name, as exported: "Hinoki Saves …zip")
    static func isBundle(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "zip" && url.lastPathComponent.lowercased().hasPrefix("hinoki saves")
    }

    private static var documents: URL {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    }

    private static func stamp() -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH.mm"
        return formatter.string(from: Date())
    }

    /// Builds the file (off the main thread). Returns it and how many saves it holds, or an error text.
    static func export(apps: [GameApp], device: String) -> Result<(URL, Int), TransferError> {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("save-transfer-\(UUID().uuidString)", isDirectory: true)
        let root = work.appendingPathComponent("Hinoki Saves", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        do {
            try fm.createDirectory(at: root.appendingPathComponent("PS Vita"), withIntermediateDirectories: true)
            try fm.createDirectory(at: root.appendingPathComponent("3DS"), withIntermediateDirectories: true)
        } catch {
            return .failure(TransferError(error.localizedDescription))
        }

        var vita: [String] = []
        var n3ds: [String] = []
        for app in apps {
            if app.is3DS {
                guard app.version != "Homebrew", let path = takeString(v3k_n3ds_save_folder(app.titleId)) else { continue }
                let source = URL(fileURLWithPath: path, isDirectory: true)
                guard let contents = try? fm.contentsOfDirectory(atPath: source.path), !contents.isEmpty else { continue }
                if (try? fm.copyItem(at: source, to: root.appendingPathComponent("3DS/\(app.titleId)", isDirectory: true))) != nil {
                    n3ds.append(app.titleId)
                }
            } else {
                var message: UnsafeMutablePointer<CChar>?
                let zipped = takeString(v3k_export_save_data(app.titleId, &message))
                _ = takeString(message)
                guard let zipped else { continue } // no save yet
                // the export lands in Save Backups: moved in here instead of copied, so nothing piles up there
                let target = root.appendingPathComponent("PS Vita/\(app.titleId).zip")
                if (try? fm.moveItem(at: URL(fileURLWithPath: zipped), to: target)) != nil {
                    vita.append(app.titleId)
                }
            }
        }
        guard !vita.isEmpty || !n3ds.isEmpty else { return .failure(TransferError(L("None of your games has a save yet."))) }

        let manifest = Manifest(device: device, date: Date(), vita: vita, n3ds: n3ds)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try? encoder.encode(manifest).write(to: root.appendingPathComponent("hinoki-saves.json"))

        // Foundation zips a folder for us when it's read "for uploading"
        var zipped: URL?
        var coordinatorError: NSError?
        var copyError: Error?
        NSFileCoordinator().coordinate(readingItemAt: root, options: .forUploading, error: &coordinatorError) { temporaryZip in
            let out = fm.temporaryDirectory.appendingPathComponent("Hinoki Saves \(stamp()).zip")
            try? fm.removeItem(at: out)
            do {
                try fm.copyItem(at: temporaryZip, to: out)
                zipped = out
            } catch {
                copyError = error
            }
        }
        guard let zipped else {
            return .failure(TransferError(coordinatorError?.localizedDescription ?? copyError?.localizedDescription ?? L("The file could not be made.")))
        }
        return .success((zipped, vita.count + n3ds.count))
    }

    /// Puts back every save in the file whose game is installed here (off the main thread). The answer
    /// says what was restored and what was skipped.
    static func restore(_ url: URL, apps: [GameApp]) -> String {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("save-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? fm.removeItem(at: work) }
        var message: UnsafeMutablePointer<CChar>?
        guard v3k_unzip(url.path, work.path, &message) else {
            return takeString(message) ?? L("The file could not be opened.")
        }
        _ = takeString(message)
        // the manifest's folder (the zip may have one folder around it, or none)
        guard let manifestURL = findManifest(in: work) else { return L("This is not a Hinoki save transfer file.") }
        let root = manifestURL.deletingLastPathComponent()

        let installed = Dictionary(apps.map { ($0.titleId, $0) }, uniquingKeysWith: { first, _ in first })
        var restored: [String] = []
        var skipped = 0
        var failures: [String] = []

        // PS Vita: the zips go through the same import as a game's Import save (it backs up the current one)
        let vitaFolder = root.appendingPathComponent("PS Vita", isDirectory: true)
        for file in (try? fm.contentsOfDirectory(at: vitaFolder, includingPropertiesForKeys: nil)) ?? [] where file.pathExtension.lowercased() == "zip" {
            let id = file.deletingPathExtension().lastPathComponent
            guard let app = installed[id], !app.is3DS else { skipped += 1; continue }
            var text: UnsafeMutablePointer<CChar>?
            if v3k_import_save_data(id, file.path, &text) {
                restored.append(app.title)
                _ = takeString(text)
            } else {
                failures.append("\(app.title): \(takeString(text) ?? L("not restored"))")
            }
        }

        // 3DS: the folder replaces the save folder, the current one kept in Save Backups first
        let n3dsFolder = root.appendingPathComponent("3DS", isDirectory: true)
        for folder in (try? fm.contentsOfDirectory(at: n3dsFolder, includingPropertiesForKeys: [.isDirectoryKey])) ?? [] {
            let id = folder.lastPathComponent
            guard let app = installed[id], app.is3DS, let path = takeString(v3k_n3ds_save_folder(id)) else { skipped += 1; continue }
            let target = URL(fileURLWithPath: path, isDirectory: true)
            // copied beside it first, then swapped in: when something fails, the save that is here stays
            let incoming = target.deletingLastPathComponent().appendingPathComponent(target.lastPathComponent + ".importing", isDirectory: true)
            defer { try? fm.removeItem(at: incoming) }
            do {
                try? fm.removeItem(at: incoming)
                try fm.createDirectory(at: incoming.deletingLastPathComponent(), withIntermediateDirectories: true)
                try fm.copyItem(at: folder, to: incoming)
            } catch {
                failures.append("\(app.title): \(error.localizedDescription)")
                continue
            }
            if let problem = SaveSwap.replace(target, with: incoming, keeping: documents.appendingPathComponent("Save Backups", isDirectory: true), as: "3DS \(id) \(stamp())") {
                failures.append("\(app.title): \(problem)")
            } else {
                restored.append(app.title)
            }
        }

        var lines: [String] = []
        if restored.isEmpty && failures.isEmpty {
            lines.append(L("None of the saves in this file belong to a game installed here. Install the games first, then import the file again."))
        } else if !restored.isEmpty {
            lines.append(String(format: L("Saves restored: %lld."), Int64(restored.count)) + " " + restored.sorted().joined(separator: ", "))
        }
        if skipped > 0 && !(restored.isEmpty && failures.isEmpty) {
            lines.append(String(format: L("%lld saves skipped: their games aren't installed here."), Int64(skipped)))
        }
        lines += failures
        if !restored.isEmpty {
            lines.append(L("What they replaced is in Files › Hinoki › Save Backups."))
        }
        return lines.joined(separator: "\n\n")
    }

    private static func findManifest(in folder: URL) -> URL? {
        let direct = folder.appendingPathComponent("hinoki-saves.json")
        if FileManager.default.fileExists(atPath: direct.path) { return direct }
        guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil) else { return nil }
        for case let url as URL in enumerator where url.lastPathComponent == "hinoki-saves.json" {
            return url
        }
        return nil
    }
}

struct TransferError: Error {
    let text: String
    init(_ text: String) { self.text = text }
}
