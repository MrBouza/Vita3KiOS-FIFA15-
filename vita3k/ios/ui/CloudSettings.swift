// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Settings sync: with "Sync settings too" on (Settings › Cloud saves), the player's app settings go
// into the cloud saves folder as "Hinoki settings.json", and their other iPhone or iPad picks them up
// the next time Hinoki opens or comes back to the front. The newer side wins.
//
// Only the settings listed here travel: what the player picked in Settings (themes, touch controls,
// controllers, HUD, music, 3DS options). Things that belong to one device stay put: the folders it
// links to, JIT pairing, screen layouts made for its screen size, per-game data, the 3DS resolution
// (set for each device's GPU), and anything Hinoki keeps for itself.

import UIKit

@MainActor
enum CloudSettings {
    static let key = "v3k.cloud.settings"
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) }

    private static let fileName = "Hinoki settings.json"
    private static let appliedKey = "v3k.cloud.settingsApplied" // the newest file time taken in
    private static let uploadedKey = "v3k.cloud.settingsUploaded" // what was last written (a digest)

    /// The app's own settings that travel
    private static let shared: [String] = [
        "hinoki.dualSenseExtras", "hinoki.instantReplay", "hinoki.layoutGrid",
        "v3k.animatedBackground", "v3k.controllerTheme", "v3k.favorites", "v3k.keepCool", "v3k.librarySort",
        "v3k.hud.enabled", "v3k.hud.opacity", "v3k.hud.position", "v3k.hud.size",
        "v3k.musicEnabled", "v3k.musicStyle", "v3k.musicVolume", "v3k.vitaMusic",
        "v3k.padDeadZoneLeft", "v3k.padDeadZoneRight", "v3k.padFullPush", "v3k.portraitMode", "v3k.quickStateShortcuts",
        "v3k.theme", "v3k.trophyBanner", "v3k.tvMode", "v3k.update.autoCheck",
        "v3k.touchDeadZoneSkip", "v3k.touchHaptics", "v3k.touchHideWithController", "v3k.touchMouseAcceleration",
        "v3k.touchMouseLook", "v3k.touchMouseSensitivity", "v3k.touchOpacity", "v3k.touchReach", "v3k.touchScale",
        "v3k.touchSeparateButtons", "v3k.touchStickDeadZone", "v3k.touchStickStyle", "v3k.touchZoneSplit", "v3k.touchZoneTop",
        "v3k.vitaHome", "v3k.vitaHome.lockScreen", "v3k.vitaHome.theme",
        "n3ds.controlStyle", "n3ds.controlsOpacity", "n3ds.controlsScale", "n3ds.coolDown", "n3ds.ffSpeed",
        "n3ds.floatingStick", "n3ds.haptics", "n3ds.hideWithController", "n3ds.motion", "n3ds.netNickname",
        "n3ds.padByLabel", "n3ds.screenLayout", "n3ds.showInputs", "n3ds.slideKeepsFirst", "n3ds.touchReach",
    ]

    /// The 3DS core's settings that travel (stored as "n3ds." + key, also given to the core)
    private static var coreKeys: [String] {
        N3DSSettings.defaults.keys.filter { $0 != "resolution_factor" }.sorted()
    }

    private static var observers: [NSObjectProtocol] = []

    /// A 3DS game is up, or a PS Vita game (the library's window is hidden while one runs;
    /// VitaSession keeps the last game's ID after it ends, so it can't tell)
    private static var inGame: Bool {
        N3DSSettings.currentGame != nil || LibraryHost.window?.isHidden == true
    }

    /// Once, when the library first loads: syncs now, when Hinoki comes back to the front, and when it
    /// goes to the background (so the other device finds this one's latest)
    static func start() {
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        let check: (Notification) -> Void = { _ in MainActor.assumeIsolated { sync(inGame: inGame) } }
        observers = [
            center.addObserver(forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main, using: check),
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main, using: check),
        ]
        sync(inGame: inGame)
    }

    private static var device: String {
        UIDevice.current.identifierForVendor?.uuidString ?? UIDevice.current.name
    }

    private struct File: Codable {
        let device: String
        let deviceName: String
        let time: Double
        let values: [String: Value]
    }

    /// A setting's value, as UserDefaults keeps it
    private enum Value: Codable, Equatable {
        case bool(Bool), int(Int), double(Double), string(String)

        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            if let v = try? c.decode(Bool.self) { self = .bool(v) }
            else if let v = try? c.decode(Int.self) { self = .int(v) }
            else if let v = try? c.decode(Double.self) { self = .double(v) }
            else { self = .string(try c.decode(String.self)) }
        }

        func encode(to encoder: Encoder) throws {
            var c = encoder.singleValueContainer()
            switch self {
            case .bool(let v): try c.encode(v)
            case .int(let v): try c.encode(v)
            case .double(let v): try c.encode(v)
            case .string(let v): try c.encode(v)
            }
        }

        init?(_ any: Any) {
            // (NSNumber holds Bools too: check the exact type)
            if let n = any as? NSNumber, CFGetTypeID(n) == CFBooleanGetTypeID() { self = .bool(n.boolValue) }
            else if let v = any as? Int { self = .int(v) }
            else if let v = any as? Double { self = .double(v) }
            else if let v = any as? String { self = .string(v) }
            else { return nil }
        }

        var any: Any {
            switch self {
            case .bool(let v): return v
            case .int(let v): return v
            case .double(let v): return v
            case .string(let v): return v
            }
        }
    }

    private static func currentValues() -> [String: Value] {
        let defaults = UserDefaults.standard
        var values: [String: Value] = [:]
        for key in shared + coreKeys.map({ "n3ds." + $0 }) {
            if let stored = defaults.object(forKey: key), let value = Value(stored) { values[key] = value }
        }
        return values
    }

    private static func digest(_ values: [String: Value]) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return (try? encoder.encode(values)).map { String(decoding: $0, as: UTF8.self) } ?? ""
    }

    /// The app opened or came back: take in newer settings from another device, then write this
    /// device's if they changed. Never during a game.
    static func sync(inGame: Bool) {
        guard enabled, !inGame, CloudSaves.shared.isOn, let folder = CloudSaves.resolveFolder() else { return }
        let me = device
        let name = UIDevice.current.name
        let applied = UserDefaults.standard.double(forKey: appliedKey)
        let values = currentValues()
        let mine = digest(values)
        let lastUploaded = UserDefaults.standard.string(forKey: uploadedKey)
        CloudSaves.queue.async {
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            let url = folder.appendingPathComponent(fileName)
            var remote: File?
            var coordinatorError: NSError?
            NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinatorError) { readURL in
                if let data = try? Data(contentsOf: readURL) { remote = try? JSONDecoder().decode(File.self, from: data) }
            }
            // another device wrote newer settings than this one last took in: take them
            if let remote, remote.device != me, remote.time > applied {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { apply(remote) }
                }
                return
            }
            guard mine != lastUploaded else { return }
            let file = File(device: me, deviceName: name, time: Date().timeIntervalSince1970, values: values)
            guard let data = try? JSONEncoder().encode(file) else { return }
            var wrote = false
            NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinatorError) { writeURL in
                wrote = (try? data.write(to: writeURL, options: .atomic)) != nil
            }
            if wrote {
                DispatchQueue.main.async {
                    UserDefaults.standard.set(mine, forKey: uploadedKey)
                    UserDefaults.standard.set(file.time, forKey: appliedKey)
                }
            }
        }
    }

    private static func apply(_ file: File) {
        let defaults = UserDefaults.standard
        let core = Set(coreKeys)
        var changed = 0
        for (key, value) in file.values {
            // only what this version knows travels: a newer version's settings stay out
            if key.hasPrefix("n3ds."), core.contains(String(key.dropFirst(5))) {
                let setting = String(key.dropFirst(5))
                let text: String
                switch value {
                case .string(let v): text = v
                case .int(let v): text = String(v)
                case .double(let v): text = String(v)
                case .bool(let v): text = v ? "1" : "0"
                }
                if N3DSSettings.value(setting) != text {
                    N3DSSettings.set(setting, text)
                    changed += 1
                }
            } else if shared.contains(key) {
                if let old = defaults.object(forKey: key).flatMap(Value.init), old == value { continue }
                defaults.set(value.any, forKey: key)
                changed += 1
            }
        }
        defaults.set(file.time, forKey: appliedKey)
        defaults.set(digest(currentValues()), forKey: uploadedKey)
        v3k_log_ui("Settings sync: \(changed) setting(s) taken from \(file.deviceName)")
    }
}
