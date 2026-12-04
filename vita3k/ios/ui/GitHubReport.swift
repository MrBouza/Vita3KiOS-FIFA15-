// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import UIKit

/// One tap from About: the problem report saved where Files can reach it, and a GitHub issue opened with
/// the device, versions and the end of the log already filled in. Opening an issue needs the player's
/// own GitHub account, so the page opens in Safari; the report zip is attached there from Files.
enum GitHubReport {
    static let repository = "oledz-i/Hinoki"
    /// GitHub turns down longer links; percent-encoding grows text, so the log tail is cut to fit
    private static let maxURLLength = 7_600

    /// This build of Hinoki, as Settings › About shows it
    static var appVersion: String {
        let info = Bundle.main.infoDictionary
        let version = info?["CFBundleShortVersionString"] as? String ?? "?"
        let build = info?["CFBundleVersion"] as? String ?? "?"
        let commit = info?["V3KCommit"] as? String
        return "\(version) (\(build)\(commit.map { ", " + $0 } ?? ""))"
    }

    /// Builds the report, keeps it in Documents/Reports and returns the issue link (nil if the report failed)
    /// game: reported from a game's page (its name and title ID are filled in)
    static func prepare(appVersion: String = GitHubReport.appVersion, game: (title: String, id: String)? = nil) -> (url: URL, report: URL?)? {
        var message: UnsafeMutablePointer<CChar>?
        let made = takeString(v3k_make_problem_report(&message))
        _ = takeString(message)

        var saved: URL?
        if let made {
            let reports = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Reports", isDirectory: true)
            try? FileManager.default.createDirectory(at: reports, withIntermediateDirectories: true)
            let target = reports.appendingPathComponent(URL(fileURLWithPath: made).lastPathComponent)
            try? FileManager.default.removeItem(at: target)
            if (try? FileManager.default.copyItem(at: URL(fileURLWithPath: made), to: target)) != nil { saved = target }
        }

        let device = UIDevice.current
        var head = """
        **What happened:**
        <!-- \(game == nil ? "Which game (title ID if you know it), what you did" : "What you did") and what went wrong -->


        \(game.map { "**Game:** \($0.title) (\($0.id))\n" } ?? "")**Device:** \(deviceModel()) · \(device.systemName) \(device.systemVersion)
        **Hinoki:** \(appVersion)
        **Core:** \(String(cString: v3k_version()))
        **JIT:** \(v3k_is_jit_enabled() ? "on" : "off")

        """
        if let saved {
            head += "**Report:** saved as `\(saved.lastPathComponent)` in Files › On My iPhone › Hinoki › Reports. Drag it into this box to attach it.\n\n"
        }

        let logPath = String(cString: v3k_log_path())
        let previousPath = URL(fileURLWithPath: logPath).deletingLastPathComponent().appendingPathComponent("vita3k-previous.log").path
        let current = tail(logPath)
        let previous = tail(previousPath)

        let title = "[Hinoki] " + (game.map { "\($0.title) (\($0.id)): " } ?? "")
        // Shrink the log tails until the whole link fits
        var budget = 4_000
        while budget >= 0 {
            var body = head
            if !current.isEmpty { body += section("End of the log", current, limit: budget) }
            if !previous.isEmpty { body += section("End of the previous session's log", previous, limit: budget / 2) }
            if let url = issueURL(body: body, title: title), url.absoluteString.count <= maxURLLength || budget == 0 {
                return (url, saved)
            }
            budget = budget > 500 ? budget - 500 : 0
            if budget == 0, let url = issueURL(body: head, title: title) { return (url, saved) }
        }
        return nil
    }

    private static func issueURL(body: String, title: String) -> URL? {
        var parts = URLComponents(string: "https://github.com/\(repository)/issues/new")
        parts?.queryItems = [
            URLQueryItem(name: "template", value: "0-hinoki-report.md"),
            URLQueryItem(name: "labels", value: "bug"),
            URLQueryItem(name: "title", value: title),
            URLQueryItem(name: "body", value: body),
        ]
        // URLComponents leaves + and & inside values alone in places GitHub reads differently
        let query = parts?.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        parts?.percentEncodedQuery = query
        return parts?.url
    }

    private static func section(_ title: String, _ text: String, limit: Int) -> String {
        guard limit > 0 else { return "" }
        let cut = text.count > limit ? String(text.suffix(limit)) : text
        // Start on a whole line
        let lines = cut.split(separator: "\n", omittingEmptySubsequences: false)
        let trimmed = (text.count > limit ? lines.dropFirst() : lines[...]).joined(separator: "\n")
        return "<details><summary>\(title)</summary>\n\n```\n\(redact(trimmed))\n```\n</details>\n\n"
    }

    /// The last part of a log file (read from the end, logs can be large)
    private static func tail(_ path: String, bytes: UInt64 = 16_384) -> String {
        guard let handle = FileHandle(forReadingAtPath: path) else { return "" }
        defer { try? handle.close() }
        let size = (try? handle.seekToEnd()) ?? 0
        try? handle.seek(toOffset: size > bytes ? size - bytes : 0)
        guard let data = try? handle.readToEnd() else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    /// Paths inside the app's container name the device's container UUID: not needed on a public page
    private static func redact(_ text: String) -> String {
        let home = NSHomeDirectory()
        return home.isEmpty ? text : text.replacingOccurrences(of: home, with: "~")
    }

    /// The model's marketing name where known ("iPhone 15 Pro"), else its identifier ("iPhone16,1")
    static func deviceName() -> String {
        let id = deviceModel()
        let names: [String: String] = [
            "iPhone10,1": "iPhone 8", "iPhone10,4": "iPhone 8", "iPhone10,2": "iPhone 8 Plus", "iPhone10,5": "iPhone 8 Plus",
            "iPhone10,3": "iPhone X", "iPhone10,6": "iPhone X", "iPhone11,2": "iPhone XS", "iPhone11,4": "iPhone XS Max",
            "iPhone11,6": "iPhone XS Max", "iPhone11,8": "iPhone XR",
            "iPhone12,1": "iPhone 11", "iPhone12,3": "iPhone 11 Pro", "iPhone12,5": "iPhone 11 Pro Max", "iPhone12,8": "iPhone SE (2nd generation)",
            "iPhone13,1": "iPhone 12 mini", "iPhone13,2": "iPhone 12", "iPhone13,3": "iPhone 12 Pro", "iPhone13,4": "iPhone 12 Pro Max",
            "iPhone14,4": "iPhone 13 mini", "iPhone14,5": "iPhone 13", "iPhone14,2": "iPhone 13 Pro", "iPhone14,3": "iPhone 13 Pro Max",
            "iPhone14,6": "iPhone SE (3rd generation)", "iPhone14,7": "iPhone 14", "iPhone14,8": "iPhone 14 Plus",
            "iPhone15,2": "iPhone 14 Pro", "iPhone15,3": "iPhone 14 Pro Max", "iPhone15,4": "iPhone 15", "iPhone15,5": "iPhone 15 Plus",
            "iPhone16,1": "iPhone 15 Pro", "iPhone16,2": "iPhone 15 Pro Max",
            "iPhone17,1": "iPhone 16 Pro", "iPhone17,2": "iPhone 16 Pro Max", "iPhone17,3": "iPhone 16", "iPhone17,4": "iPhone 16 Plus",
            "iPhone17,5": "iPhone 16e", "iPhone18,1": "iPhone 17 Pro", "iPhone18,2": "iPhone 17 Pro Max", "iPhone18,3": "iPhone 17",
            "iPhone18,4": "iPhone Air",
        ]
        if let name = names[id] { return name }
        return id.hasPrefix("iPad") ? "iPad (\(id))" : id
    }

    static func deviceModel() -> String {
        var info = utsname()
        uname(&info)
        return withUnsafeBytes(of: &info.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
    }
}
