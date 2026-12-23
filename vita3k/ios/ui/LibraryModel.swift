// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import CryptoKit
import Foundation
import SwiftUI
import UIKit

enum GameShelf: String, CaseIterable {
    case all = "All", recent = "Recent", favorites = "Favorites", unplayed = "Unplayed", most = "Most played"
}

enum LibrarySystem: String, CaseIterable {
    case all = "All systems", vita = "Vita", threeDS = "3DS", nintendoSwitch = "Switch"
}

struct GameApp: Codable, Identifiable, Hashable {
    let titleId: String
    let title: String
    let version: String
    let category: String
    let iconPath: String
    let path: String
    let lastPlayed: Int64
    let playTime: Int64
    let customConfig: Bool
    /// Vita3K compatibility list: -1 unknown, 0 nothing ... 6 playable
    let compat: Int
    let compatIssue: Int

    var id: String { titleId }
    var isSwitch: Bool { category == "switch" }

    var librarySystem: LibrarySystem { isSwitch ? .nintendoSwitch : (is3DS ? .threeDS : .vita) }

    static func browse(_ apps: [GameApp], query: String, system: LibrarySystem, shelf: GameShelf,
                       favorites: Set<String>, pinFavorites: Bool = false) -> [GameApp] {
        let terms = query.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var matches = apps.filter { app in
            if system != .all && app.librarySystem != system { return false }
            switch shelf {
            case .recent: if !pinFavorites && app.lastPlayed <= 0 { return false }
            case .unplayed: if app.lastPlayed > 0 || app.playTime > 0 { return false }
            case .favorites: if !favorites.contains(app.titleId) { return false }
            case .most: if !pinFavorites && app.playTime <= 0 { return false }
            default: break
            }
            return terms.allSatisfy { term in
                app.title.localizedStandardContains(term) || app.titleId.localizedStandardContains(term) ||
                    app.librarySystem.rawValue.localizedStandardContains(term)
            }
        }
        // The classic grid receives the library in title order already.
        if pinFavorites && shelf == .all {
            if favorites.isEmpty { return matches }
            return matches.filter { favorites.contains($0.titleId) } + matches.filter { !favorites.contains($0.titleId) }
        }
        matches.sort { a,b in
            if pinFavorites && favorites.contains(a.titleId) != favorites.contains(b.titleId) {
                return favorites.contains(a.titleId)
            }
            if shelf == .recent && a.lastPlayed != b.lastPlayed { return a.lastPlayed > b.lastPlayed }
            if shelf == .most && a.playTime != b.playTime { return a.playTime > b.playTime }
            let order = a.title.localizedStandardCompare(b.title)
            return order == .orderedSame ? a.titleId < b.titleId : order == .orderedAscending
        }
        return matches
    }

    var compatibility: Compatibility? { Compatibility(rawValue: compat) }

    /// Read and decoded once, then kept: the library, home screen and pages asked for it on every
    /// redraw (each time the library changed), decoding the PNG from storage each time. A new picture at
    /// the same path (artwork fetched again) is told apart by its date.
    var icon: UIImage? {
        guard !iconPath.isEmpty else { return nil }
        let date = (try? FileManager.default.attributesOfItem(atPath: iconPath)[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let key = "\(iconPath)|\(date)" as NSString
        if let cached = Self.iconCache.object(forKey: key) { return cached }
        guard let image = UIImage(contentsOfFile: iconPath) else { return nil }
        let ready = image.preparingForDisplay() ?? image
        let cost = ready.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        Self.iconCache.setObject(ready, forKey: key, cost: cost)
        return ready
    }

    private static let iconCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 32 * 1024 * 1024
        return cache
    }()
}

/// States of the Vita3K compatibility list (github.com/Vita3K/compatibility)
enum Compatibility: Int {
    case nothing = 0, bootable, intro, menu, ingameLess, ingameMore, playable

    var label: String {
        switch self {
        case .nothing: "Nothing"
        case .bootable: "Boots"
        case .intro: "Intro"
        case .menu: "Menus"
        case .ingameLess: "In game −"
        case .ingameMore: "In game +"
        case .playable: "Playable"
        }
    }

    var detail: String {
        switch self {
        case .nothing: "Doesn't start in Vita3K yet"
        case .bootable: "Starts, but doesn't get past a black screen"
        case .intro: "Shows its intro, then stops"
        case .menu: "Reaches the menus but not gameplay"
        case .ingameLess: "Reaches gameplay with major problems"
        case .ingameMore: "Gameplay works with some problems"
        case .playable: "Playable from start to finish"
        }
    }

    var color: Color {
        switch self {
        case .nothing, .bootable: .red
        case .intro, .menu: .orange
        case .ingameLess: .yellow
        case .ingameMore: .mint
        case .playable: .green
        }
    }
}

struct EmulatorSettings: Codable {
    var resolutionMultiplier: Double = 1
    var anisotropicFiltering: Int = 1
    var audioVolume: Int = 100
    var screenFilter: String = "Bilinear"
    var vSync: Bool = true
    var cpuOpt: Bool = true
    var ngsEnable: Bool = true
    var highAccuracy: Bool = false
    var stretchDisplay: Bool = false
    var performanceOverlay: Bool = false
    var textureCache: Bool = true
    var turboMode: Bool = false
    var pstvMode: Bool = false
    var memoryMapping: Bool = true
    var fpsHack: Bool = false
    var asyncShaders: Bool = true
    var motion: Bool = true
    var surfaceSync: Bool = false
    var showCompileShaders: Bool = true
    var shaderCache: Bool = true
    var importTextures: Bool = false
    var sysButton: Int = 1
    var sysLang: Int = 1
    var nativeBuffer: Bool = false
    var mappingMode: String = "double-buffer"
    var psnSignedIn: Bool = false
    var adhocRelay: Bool = false
    var adhocRelayServer: String = ""
    var adhocRelayRoom: String = ""
    var adhocRelayKey: String = ""
    var userName: String = ""
}

struct StorageInfo: Codable {
    var path: String = ""
    var custom: Bool = false
    var freeBytes: UInt64 = 0
    var totalBytes: UInt64 = 0
    var note: String = ""

    var freeText: String {
        ByteCountFormatter.string(fromByteCount: Int64(freeBytes), countStyle: .file) + " free"
    }

    /// "81 GB of 128 GB used", like Settings › General › iPhone Storage
    var usedText: String {
        let used = totalBytes > freeBytes ? totalBytes - freeBytes : 0
        return ByteCountFormatter.string(fromByteCount: Int64(used), countStyle: .file) + " of "
            + ByteCountFormatter.string(fromByteCount: Int64(totalBytes), countStyle: .file) + " used"
    }
}

struct CrashReport: Codable, Identifiable {
    let report: String
    let log: String
    var id: String { report }
}

struct PackageInfo: Decodable {
    let kind: String
    let titleId: String
    let title: String
    let contentId: String
    let zrif: String
    let gameInstalled: Bool
}

/// One file or folder waiting to be installed
struct PendingImport: Identifiable {
    let id = UUID()
    let url: URL
    var zrif: String = ""
    /// For a .pkg: "game", "update", "dlc", "theme" or "unknown"
    var packageKind = ""
    var packageTitle = ""

    var name: String { url.lastPathComponent }
    var kind: Int32 { v3k_install_kind(url.path) }
    var isPackage: Bool { kind == 3 }
}

struct InstallProgress {
    var name: String
    var percent: Double
    var remaining: Int
}

/// Boxes a progress handler so it can travel through the C callback's context pointer
private final class ProgressBox {
    let handler: (Double) -> Void
    init(_ handler: @escaping (Double) -> Void) { self.handler = handler }
}

func takeString(_ pointer: UnsafeMutablePointer<CChar>?) -> String? {
    guard let pointer else { return nil }
    defer { v3k_free_string(pointer) }
    return String(cString: pointer)
}

@MainActor
final class LibraryModel: ObservableObject {
    @Published var switchLaunch: GameApp?
    @Published var apps: [GameApp] = []
    @Published var firmwareState: Int32 = 0
    @Published var jitEnabled = false
    @Published var jitStatus = ""
    @Published var jitPreparing = false
    @Published var jitCanRequest = false
    @Published var jitProgress = 0
    @Published var jitTarget = 0
    @Published var settingUpJIT = false
    @Published var settings = EmulatorSettings()
    @Published var storage = StorageInfo()
    @Published var storageBusy = false

    @Published var installProgress: InstallProgress?
    @Published var lastMessage: String?
    /// how the session that just ended went (the card at the top of the library)
    @Published var recap: SessionRecap.Recap?
    @Published var packageNeedingLicense: PendingImport?
    /// Set to ask the library to launch a game (from the game settings sheet)
    @Published var launchRequested: GameApp?
    /// How the previous session ended, if it crashed (shown once)
    @Published var crashReport: CrashReport?
    /// Crash Guard: the game crashed last time, how to start it (CrashGuard.swift)
    @Published var crashGuardPrompt: CrashGuard.Prompt?
    /// Almost no free storage before a game: saves could fail to write (the game to start anyway)
    @Published var lowStorageApp: (app: GameApp, stateSlot: Int?, skipMods: Bool, safe: Bool?, freeMB: Int)?
    /// The last PS Vita session didn't end normally and left a checkpoint: offer to resume from it (once)
    @Published var interruptedResume: ResumeAfterInterruption.Offer?

    private var queue: [PendingImport] = []
    private var installing = false

    /// An import is running or waiting: its files may sit in the temporary folders
    var isImporting: Bool { installing || packageNeedingLicense != nil || !queue.isEmpty }

    var hasFirmware: Bool { firmwareState & 2 != 0 }
    var hasFonts: Bool { firmwareState & 4 != 0 }
    var version: String { String(cString: v3k_version()) }
    var storagePath: String { String(cString: v3k_storage_path()) }

    /// Only the JIT fields, and only the ones that changed: polled while JIT is prepared. Publishing
    /// unchanged values (or the whole game list) made SwiftUI redraw the home screen 4 times a second
    func reloadJIT() {
        func set<T: Equatable>(_ path: ReferenceWritableKeyPath<LibraryModel, T>, _ value: T) {
            if self[keyPath: path] != value { self[keyPath: path] = value }
        }
        let wasPreparing = jitPreparing
        set(\.jitEnabled, v3k_is_jit_enabled())
        set(\.jitPreparing, v3k_jit_preparing())
        set(\.jitCanRequest, v3k_jit_can_request())
        set(\.jitProgress, Int(v3k_jit_progress()))
        set(\.jitTarget, Int(v3k_jit_target()))
        set(\.jitStatus, takeString(v3k_jit_status_text()) ?? "")
        if jitPreparing && !settingUpJIT && !jitPolling {
            // JIT is being set up in the background: look again shortly
            jitPolling = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.jitPolling = false
                self?.reloadJIT()
            }
        } else if wasPreparing && !jitPreparing {
            // Done: the full refresh once (games may need JIT state)
            reload()
        }
    }

    private var jitPolling = false

    func reload() {
        reloadJIT()
        firmwareState = v3k_firmware_state()
        if let json = takeString(v3k_apps_json()), let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode([GameApp].self, from: data) {
            let sorted = (decoded + SwitchCatalog.games()).sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
            if sorted != apps { apps = sorted }
            if #available(iOS 16.0, *) { HinokiGame.remember(sorted) }
            HinokiSpotlight.index(sorted)
        }
        fetch3DSArt()
        fetchSwitchIcons()
        // Cloud saves: once per app launch, both ways (newer saves from the user's other devices)
        if !Self.cloudSyncedAtStart && !apps.isEmpty && CloudSaves.shared.isOn {
            Self.cloudSyncedAtStart = true
            CloudSaves.shared.syncAll(apps.filter { !$0.isSwitch })
        }
        CloudSettings.start()
        if let json = takeString(v3k_storage_info_json()), let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(StorageInfo.self, from: data) {
            storage = decoded
        }
        if let json = takeString(v3k_settings_json()), let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(EmulatorSettings.self, from: data) {
            settings = decoded
        }
    }

    private var fetchingSwitchIcons = false
    private var attemptedIcons = Set<String>()

    private func fetchSwitchIcons() {
        guard !fetchingSwitchIcons, !N3DSArt.steamGridKey.isEmpty,
              apps.contains(where: { $0.isSwitch }) else { return }
        fetchingSwitchIcons = true
        Task {
            defer { fetchingSwitchIcons = false }
            while !N3DSArt.steamGridKey.isEmpty,
                  let game = apps.first(where: { $0.isSwitch && !FileManager.default.fileExists(atPath: $0.iconPath)
                      && !attemptedIcons.contains($0.id + "|" + $0.title) }) {
                attemptedIcons.insert(game.id + "|" + game.title)
                do {
                    let wanted = N3DSArt.normalized(game.title)
                    guard !wanted.isEmpty,
                          let match = try await N3DSArt.steamGridGames(game.title).first(where: { N3DSArt.normalized($0.name) == wanted }),
                          let icon = try await N3DSArt.switchIcons(game: match.id).first,
                          let png = try await N3DSArt.switchPNG(icon.full),
                          apps.contains(where: { $0.id == game.id && $0.title == game.title && $0.iconPath == game.iconPath }),
                          !FileManager.default.fileExists(atPath: game.iconPath) else { continue }
                    try SwitchCatalog.storeIcon(png, for: game)
                    reload()
                } catch let error as NSError {
                    if error.code == 401 || error.code == 429 || error.domain == NSURLErrorDomain {
                        attemptedIcons.remove(game.id + "|" + game.title)
                        break
                    }
                }
            }
        }
    }

    private var fetchingArt = false

    /// Box art for 3DS games (GameTDB, libretro, SteamGridDB), in the background; the home screen redraws when some arrives
    func fetch3DSArt() {
        guard !fetchingArt, apps.contains(where: { $0.is3DS }) else { return }
        fetchingArt = true
        Task.detached(priority: .utility) {
            var added = v3k_n3ds_fetch_art()
            // what GameTDB didn't have: libretro's 3DS box art, then SteamGridDB (with a key)
            if await N3DSArt.fillMissing() { added = true }
            let changed = added
            await MainActor.run {
                self.fetchingArt = false
                if changed {
                    VitaImageCache.forgetAll()
                    self.objectWillChange.send()
                }
            }
        }
    }

    /// Picks up the report of a crash in the previous session (once per launch)
    func checkForCrashReport() {
        // Wait until JIT setup is done: StikDebug pauses the app while it works, which made the
        // report hard to close
        if v3k_jit_preparing() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.checkForCrashReport() }
            return
        }
        if let json = takeString(v3k_take_crash_report()), let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(CrashReport.self, from: data) {
            crashReport = decoded
            CrashGuard.noteCrash()
        }
    }

    /// Compatibility list (once a day) and game fixes list (every launch), in the background
    func updateOnlineLists() {
        let defaults = UserDefaults.standard
        let lastCompat = defaults.double(forKey: "v3k.compatUpdated")
        let compatDue = Date().timeIntervalSince1970 - lastCompat > 24 * 3600
        DispatchQueue.global(qos: .utility).async {
            _ = v3k_update_game_fixes()
            var compatUpdated = false
            if compatDue && v3k_update_compat_db() {
                compatUpdated = true
            }
            DispatchQueue.main.async {
                if compatUpdated { defaults.set(Date().timeIntervalSince1970, forKey: "v3k.compatUpdated") }
                self.reload()
            }
        }
    }

    func refresh() {
        v3k_refresh_apps()
        reload()
    }

    private static var cloudSyncedAtStart = false

    /// safe: nil asks first when the game crashed last time (Crash Guard), true starts it safely
    func launch(_ app: GameApp, stateSlot: Int? = nil, skipMods: Bool = false, safe: Bool? = nil, storageChecked: Bool = false) {
        if safe == nil, !app.is3DS, let crash = CrashGuard.pending(app.titleId) {
            crashGuardPrompt = CrashGuard.Prompt(app: app, stateSlot: stateSlot, skipMods: skipMods, crash: crash)
            return
        }
        // a full phone: saves, save states and the shader cache fail to write (asked at most once a day)
        if !storageChecked, let free = Self.freeStorageMB(), free < 500,
           Date().timeIntervalSince1970 - UserDefaults.standard.double(forKey: "hinoki.lowStorageAsked") > 24 * 3600 {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "hinoki.lowStorageAsked")
            v3k_log_ui("Low storage before a game: \(free) MB free")
            lowStorageApp = (app, stateSlot, skipMods, safe, free)
            return
        }
        // The last Switch game is still giving its memory back: this one starts right after
        if SwitchTeardown.shared.closing {
            SwitchTeardown.shared.afterwards(app.title) { [weak self] in
                self?.launch(app, stateSlot: stateSlot, skipMods: skipMods, safe: safe, storageChecked: true)
            }
            return
        }
        if app.isSwitch {
            guard switchLaunch == nil else { return }
            if SwitchTeardown.shared.stuck {
                lastMessage = L("The last Switch game didn't close completely. Close Hinoki in the app switcher and open it again to play another one. PS Vita and 3DS games still start.")
                return
            }
            if safe != nil { CrashGuard.answered(app.titleId) }
            if safe == true { v3k_log_ui("Crash Guard: safe start of \(app.title)") }
            setenv("HINOKI_SWITCH_SAFE", safe == true ? "1" : "0", 1)
            setenv("HINOKI_SWITCH_SKIP_MODS", skipMods || safe == true ? "1" : "0", 1)
            CrashGuard.gameStarted(app.titleId)
            SwitchCatalog.played(app.titleId)
            MenuMusic.shared.switchPlayback(true)
            switchLaunch = app
            return
        }
        let safeStart = safe == true
        if safeStart, let crash = CrashGuard.pending(app.titleId), crash.early {
            _ = v3k_delete_shader_cache(app.titleId)
        }
        if safe != nil { CrashGuard.answered(app.titleId) }
        // Cloud saves: the newer save from the cloud first (Settings › Cloud saves)
        CloudSaves.shared.beforeLaunch(app) { [weak self] in
            self?.launchNow(app, stateSlot: safeStart ? nil : stateSlot, skipMods: skipMods || safeStart, safe: safeStart)
        }
    }

    /// Free space on the phone in MB (what iOS can make room for when something important is saved)
    static func freeStorageMB() -> Int? {
        let home = URL(fileURLWithPath: NSHomeDirectory())
        guard let values = try? home.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]),
              let bytes = values.volumeAvailableCapacityForImportantUsage, bytes > 0 else { return nil }
        return Int(bytes / 1_048_576)
    }

    private func launchNow(_ app: GameApp, stateSlot: Int?, skipMods: Bool, safe: Bool = false) {
        if app.is3DS {
            N3DSLauncher.launch(app, model: self)
            return
        }
        // Fast CPU: the game fixes list can turn it off (or on) for a game
        // Fast CPU's flags change nothing on the iPhone's JIT backend (arm64): only a game fix still sets them,
        // a value left from the removed setting no longer does
        v3k_set_fast_cpu(v3k_game_fix_flag(app.titleId, "fast-cpu") == 1)
        // The overlay is drawn by the app now (PerformanceHUD.swift): keep the core's own one off
        if settings.performanceOverlay {
            _ = v3k_set_setting_bool("performance-overlay", false)
            UserDefaults.standard.set(true, forKey: "v3k.hud.enabled")
            settings.performanceOverlay = false
        }
        // Renderer: Vulkan through MoltenVK, or the native Metal one (global setting, per-game override)
        setenv("V3K_RENDERER", Renderer.effective(for: app.titleId), 1)
        // Per-game "Precise shader math" (read by the renderer when the game starts)
        setenv("V3K_PRECISE_SHADER_MATH", UserDefaults.standard.bool(forKey: "v3k.preciseMath.\(app.titleId)") ? "1" : "0", 1)
        // Per-game "Vertex realignment" (on unless the player turned it off for this game)
        setenv("V3K_VERTEX_REALIGN_USER_OFF", UserDefaults.standard.bool(forKey: "v3k.vertexRealignOff.\(app.titleId)") ? "1" : "0", 1)
        // Per-game frame generation (the game menu can change it while playing)
        FrameGeneration.apply(for: app.titleId)
        let profile = GamePerformanceProfile.current(for: app)
        VitaSession.performanceProfile = profile
        setenv("HINOKI_VITA_PROFILE", profile.rawValue, 1)
        if profile != .custom {
            v3k_set_frame_generation_continuous(profile == .smooth)
            v3k_set_frame_generation(profile == .smooth)
        }
        if safe {
            // Crash Guard's safe start, for this launch only
            setenv("V3K_RENDERER", "vulkan", 1)
            v3k_set_frame_generation_continuous(false)
            v3k_set_frame_generation(false)
            v3k_log_ui("Crash Guard: safe start of \(app.titleId)")
        }
        let pstv = UserDefaults.standard.integer(forKey: "v3k.pstv.\(app.titleId)")
        setenv("V3K_PSTV_GAME", pstv == 1 ? "1" : pstv == 2 ? "0" : "", 1)
        if let stateSlot {
            let statePath = SaveStates.path(app.titleId, slot: stateSlot)
            guard let info = SaveStates.info(atPath: statePath), info.titleId == app.titleId, info.appVersion == app.version else {
                lastMessage = L("This state is missing or belongs to a different game version.")
                return
            }
            v3k_savestate_restore_on_launch(statePath)
        } else {
            v3k_savestate_restore_on_launch(nil)
        }
        setenv("V3K_VITA_SKIP_MODS", skipMods ? "1" : "0", 1)
        VitaSession.appVersion = app.version
        VitaSession.gamePath = app.folder
        VitaSession.title = app.title
        VitaSession.titleId = app.titleId
        VitaSession.iconPath = app.iconPath
        let startedAt = Date()
        VitaSession.startedAt = startedAt
        ResumeAfterInterruption.gameStarted(titleId: app.titleId, at: startedAt)
        SessionRecap.shared.start(titleId: app.titleId, title: app.title, is3DS: false,
                                  renderer: getenv("V3K_RENDERER").map { String(cString: $0) })
        CrashGuard.gameStarted(app.titleId)
        v3k_set_touchpad_port(Int32(UserDefaults.standard.object(forKey: "v3k.touchpadPort") as? Int ?? -1))
        v3k_set_turbo_buttons(UInt32(TurboButtonsView.mask))
        v3k_set_sticky_buttons(UInt32(TurboButtonsView.stickyMask))
        VitaButtonMapView.applyGameBinds(app.titleId)
        v3k_request_launch(app.titleId)
        InstantReplay.shared.gameStarted()
        DualSenseExtras.shared.gameStarted(.vita)
        HinokiHandoff.playing(titleId: app.titleId, title: app.title)
    }

    /// Asks the attached JIT script for executable memory, then reports whether JIT is ready.
    /// The debugger pauses the whole app while it works, so the overlay is shown first.
    func setUpJIT(completion: @escaping (Bool) -> Void) {
        // already under way (the launch-time setup, or a game tapped meanwhile): report when that one ends
        guard !settingUpJIT else { waitForJIT(completion: completion); return }
        withAnimation(.easeOut(duration: 0.25)) { settingUpJIT = true }
        // long enough for the card to be on screen before the debugger pauses the app
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            v3k_jit_request()
            self.waitForJIT(completion: completion)
        }
    }

    private func waitForJIT(completion: @escaping (Bool) -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) {
            if v3k_jit_preparing() {
                self.waitForJIT(completion: completion)
                return
            }
            self.reload()
            withAnimation(.easeInOut(duration: 0.45)) { self.settingUpJIT = false }
            completion(self.jitEnabled)
        }
    }

    func deleteSaveData(_ app: GameApp) {
        guard !app.isSwitch else { return }
        lastMessage = v3k_delete_save_data(app.titleId) ? "Save data of \(app.title) deleted." : "\(app.title) has no save data to delete."
    }

    // MARK: Storage location

    /// Uses a folder on the device or an external drive for games, saves and firmware. The folder is
    /// remembered as a bookmark so it can be reopened on the next launch.
    func chooseStorage(_ url: URL) {
        _ = url.startAccessingSecurityScopedResource() // kept open: games run from there
        guard let bookmark = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
            lastMessage = "Hinoki can't keep access to that folder. Try another location."
            return
        }
        let previous = UserDefaults.standard.data(forKey: "v3k.storageBookmark")
        UserDefaults.standard.set(bookmark, forKey: "v3k.storageBookmark")
        let path = url.path
        storageBusy = true
        Task.detached(priority: .userInitiated) {
            var message: UnsafeMutablePointer<CChar>?
            let ok = v3k_set_storage_folder(path, &message)
            let text = takeString(message) ?? ""
            await MainActor.run {
                if !ok { UserDefaults.standard.set(previous, forKey: "v3k.storageBookmark") }
                self.storageBusy = false
                self.lastMessage = text
                self.reload()
            }
        }
    }

    func useInternalStorage() {
        UserDefaults.standard.removeObject(forKey: "v3k.storageBookmark")
        storageBusy = true
        Task.detached(priority: .userInitiated) {
            var message: UnsafeMutablePointer<CChar>?
            _ = v3k_use_internal_storage(&message)
            let text = takeString(message) ?? ""
            await MainActor.run {
                self.storageBusy = false
                self.lastMessage = text
                self.reload()
            }
        }
    }

    func delete(_ app: GameApp) {
        guard !app.isSwitch else { return }
        if app.is3DS {
            _ = v3k_n3ds_remove(app.titleId)
            reload()
            return
        }
        if v3k_delete_app(app.titleId) {
            reload()
        }
    }

    // MARK: Importing

    func enqueue(_ urls: [URL]) {
        let switchFiles = urls.filter { SwitchCatalog.isGame($0) }
        if !switchFiles.isEmpty {
            let before = Set(apps.filter { $0.isSwitch }.map { $0.path })
            let failed = SwitchCatalog.remember(switchFiles)
            reload()
            let added = apps.filter { $0.isSwitch && !before.contains($0.path) && switchFiles.map(\.path).contains($0.path) }
            var message = added.count == 1 ? "Imported \(added[0].title) into LiveArea." : "Imported \(added.count) Switch games into LiveArea."
            let existing = switchFiles.count - failed - added.count
            if existing > 0 { message += " Already in your library: \(existing)." }
            if failed > 0 { message += " Could not access \(failed) file(s). Make sure they are downloaded and readable in Files." }
            if !added.isEmpty { message += " Keep the original game files in place." }
            lastMessage = message
        }
        let urls = urls.filter { !SwitchCatalog.isGame($0) }
        if urls.isEmpty { return }
        // Licenses (work.bin, .rif, .zrif) before the games picked with them, so those find them
        let isLicense: (URL) -> Bool = { url in
            let accessing = url.startAccessingSecurityScopedResource()
            defer { if accessing { url.stopAccessingSecurityScopedResource() } }
            return v3k_install_kind(url.path) == 5
        }
        let ordered = urls.filter(isLicense) + urls.filter { !isLicense($0) }
        for url in ordered {
            var item = PendingImport(url: url)
            if item.isPackage {
                let accessing = url.startAccessingSecurityScopedResource()
                if let stored = takeString(v3k_zrif_next_to(url.path)) {
                    item.zrif = stored
                }
                // Updates use the installed game's license; games and DLC may already have theirs
                if let json = takeString(v3k_pkg_info_json(url.path)), let data = json.data(using: .utf8),
                   let info = try? JSONDecoder().decode(PackageInfo.self, from: data) {
                    item.packageKind = info.kind
                    item.packageTitle = info.title
                    if item.zrif.isEmpty { item.zrif = info.zrif }
                }
                if accessing { url.stopAccessingSecurityScopedResource() }
            }
            queue.append(item)
        }
        processNext()
    }

    /// Called once the user entered (or skipped) the zRIF of the package being asked about
    func provideLicense(_ zrif: String) {
        guard var item = packageNeedingLicense else { return }
        packageNeedingLicense = nil
        item.zrif = zrif.trimmingCharacters(in: .whitespacesAndNewlines)
        install(item)
    }

    private func processNext() {
        guard !installing, packageNeedingLicense == nil, !queue.isEmpty else { return }
        let item = queue.removeFirst()
        // An update never needs a key of its own (it uses the game's), and themes have none
        if item.isPackage && item.zrif.isEmpty && item.packageKind != "update" && item.packageKind != "theme" {
            packageNeedingLicense = item
            return
        }
        install(item)
    }

    private func install(_ item: PendingImport) {
        installing = true
        installProgress = InstallProgress(name: item.name, percent: 0, remaining: queue.count)

        // A save transfer file (Settings › Cloud saves › Export all saves): its saves are put back
        if SaveTransfer.isBundle(item.url) {
            let url = item.url
            let apps = self.apps
            Task.detached(priority: .userInitiated) {
                let accessing = url.startAccessingSecurityScopedResource()
                let text = SaveTransfer.restore(url, apps: apps)
                if accessing { url.stopAccessingSecurityScopedResource() }
                await MainActor.run {
                    self.installing = false
                    self.installProgress = nil
                    self.lastMessage = text
                    self.reload()
                    self.processNext()
                }
            }
            return
        }

        let box = ProgressBox { [weak self] percent in
            Task { @MainActor in self?.installProgress?.percent = percent }
        }
        let context = Unmanaged.passRetained(box).toOpaque()
        let url = item.url
        let zrif = item.zrif

        Task.detached(priority: .userInitiated) {
            let accessing = url.startAccessingSecurityScopedResource()
            var message: UnsafeMutablePointer<CChar>?
            let ok = v3k_install(url.path, zrif, { ctx, percent in
                guard let ctx else { return }
                Unmanaged<ProgressBox>.fromOpaque(ctx).takeUnretainedValue().handler(Double(percent))
            }, context, &message)
            if accessing { url.stopAccessingSecurityScopedResource() }
            Unmanaged<ProgressBox>.fromOpaque(context).release()
            let text = takeString(message) ?? (ok ? "Installed." : "Installation failed.")

            await MainActor.run {
                self.installing = false
                self.installProgress = nil
                self.lastMessage = "\(item.name): \(text)"
                self.reload()
                self.processNext()
            }
        }
    }

    /// Adds a license from a typed or pasted zRIF
    /// Artic Base: a "Play from your 3DS" tile for a 3DS on the same Wi-Fi
    func addArticBase(_ address: String) {
        var message: UnsafeMutablePointer<CChar>?
        let ok = v3k_n3ds_add_artic(address, &message)
        lastMessage = takeString(message).map { L($0) } ?? (ok ? L("Added.") : L("The address could not be used."))
        reload()
    }

    func installZrif(_ text: String) {
        let zrif = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !zrif.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            var message: UnsafeMutablePointer<CChar>?
            let ok = v3k_install_zrif(zrif, &message)
            let text = takeString(message) ?? (ok ? "License added." : "The license could not be added.")
            await MainActor.run {
                self.lastMessage = text
                self.reload()
            }
        }
    }

    // MARK: Settings

    func setNumber(_ key: String, _ value: Double) {
        _ = v3k_set_setting_number(key, value)
    }

    func setBool(_ key: String, _ value: Bool) {
        _ = v3k_set_setting_bool(key, value)
    }

    func setString(_ key: String, _ value: String) {
        _ = v3k_set_setting_string(key, value)
    }
}

enum VitaResolution {
    static let factors: [Double] = [0.5, 0.75, 1, 1.25, 1.5, 1.75, 2, 2.5, 3, 3.5, 4, 5, 6, 7, 8, 9, 10]
}

/// Which renderer draws PS Vita games: Vulkan through MoltenVK (the default), or the native Metal
/// renderer (experimental). Settings › Graphics, and per game in its settings.
enum Renderer {
    static let globalKey = "v3k.renderer"

    static func gameKey(_ titleId: String) -> String { "v3k.renderer.\(titleId)" }

    /// The game's own choice, if it has one ("vulkan" or "metal")
    static func gameOverride(_ titleId: String) -> String? {
        let own = UserDefaults.standard.string(forKey: gameKey(titleId))
        return own == "vulkan" || own == "metal" ? own : nil
    }

    /// "vulkan" or "metal" for this game
    static func effective(for titleId: String) -> String {
        let defaults = UserDefaults.standard
        if let own = defaults.string(forKey: gameKey(titleId)), own == "vulkan" || own == "metal" {
            return own
        }
        return defaults.string(forKey: globalKey) == "metal" ? "metal" : "vulkan"
    }

    static let note = "Vulkan runs through MoltenVK and supports every feature. Metal draws natively, without MoltenVK in between, and is experimental: frame generation and MetalFX work, and some effects may still be missing. Applies from the next game launch."
}

// Reading the shared catalog must never load the emulator or allocate JIT memory.
enum SwitchCatalog {
    static func rename(_ game: GameApp, to name: String) {
        guard game.isSwitch else { return }
        let clean = String(name.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        let key = "eden.title." + game.id
        if clean.isEmpty { UserDefaults.standard.removeObject(forKey: key) }
        else { UserDefaults.standard.set(clean, forKey: key) }
    }

    static func storeIcon(_ data: Data, for game: GameApp) throws {
        guard game.isSwitch, !game.id.contains("/") else { throw CocoaError(.fileWriteInvalidFileName) }
        let root = try FileManager.default.url(for: .documentDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        let dir = root.appendingPathComponent("Eden/icons")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try data.write(to: dir.appendingPathComponent(game.id + ".png"), options: .atomic)
    }

    static let key = "dev.edenios.Eden.romBookmarks"
    static func isGame(_ url: URL) -> Bool {
        ["nsp", "xci", "nca", "nro", "nso", "kip"].contains(url.pathExtension.lowercased())
    }

    static func remember(_ files: [URL]) -> Int {
        var marks = UserDefaults.standard.array(forKey: key) as? [Data] ?? []
        var failed = 0
        for url in files {
            let held = url.startAccessingSecurityScopedResource()
            defer { if held { url.stopAccessingSecurityScopedResource() } }
            guard FileManager.default.isReadableFile(atPath: url.path),
                  (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true,
                  let data = try? url.bookmarkData(options: [], includingResourceValuesForKeys: nil, relativeTo: nil) else {
                failed += 1
                continue
            }
            var stale = false
            guard (try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil, bookmarkDataIsStale: &stale)) != nil else {
                failed += 1
                continue
            }
            marks.removeAll { old in
                (try? URL(resolvingBookmarkData: old, options: [], relativeTo: nil, bookmarkDataIsStale: &stale))?.path == url.path
            }
            marks.append(data)
        }
        UserDefaults.standard.set(marks, forKey: key)
        return failed
    }

    /// Now the most recent game, in every list. The player also notes this, but by a name it works out itself from
    /// the file's path, and iOS writes the same path in more than one way
    static func played(_ id: String) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "eden.recent." + id)
    }

    static func games() -> [GameApp] {
        let fm = FileManager.default
        guard let root = fm.urls(for: .documentDirectory, in: .userDomainMask).first?.appendingPathComponent("Eden") else { return [] }
        var urls = (try? fm.contentsOfDirectory(at: root.appendingPathComponent("roms"),
                                                includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        for mark in UserDefaults.standard.array(forKey: key) as? [Data] ?? [] {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: mark, options: [], relativeTo: nil, bookmarkDataIsStale: &stale) {
                urls.append(url)
            }
        }
        var seen = Set<String>()
        return urls.compactMap { url -> GameApp? in
            guard isGame(url), seen.insert(url.path).inserted else { return nil }
            let filename = url.deletingPathExtension().lastPathComponent
            let identity = url.path.hasPrefix(root.path + "/") ? url.lastPathComponent : url.path
            let id = "NX" + SHA256.hash(data: Data(identity.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
            let icons = root.appendingPathComponent("icons")
            let cleaned = filename.replacingOccurrences(of: #"\s*\[[^\]]*\]"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let title = UserDefaults.standard.string(forKey: "eden.title." + id) ?? (cleaned.isEmpty ? filename : cleaned)
            let custom = icons.appendingPathComponent(id + ".png")
            let legacy = icons.appendingPathComponent(filename + ".png")
            let icon = [custom, legacy, icons.appendingPathComponent(url.lastPathComponent + ".jpg")]
                .first { fm.fileExists(atPath: $0.path) } ?? icons.appendingPathComponent(url.lastPathComponent + ".jpg")
            let prefs = UserDefaults.standard
            let played = Int64(prefs.object(forKey: "eden.recent." + id) as? Double ??
                               prefs.double(forKey: "eden.last." + url.lastPathComponent))
            let duration = Int64(prefs.double(forKey: "eden.seconds." + id))
            return GameApp(titleId: id, title: title, version: url.pathExtension.uppercased(), category: "switch",
                           iconPath: icon.path, path: url.path, lastPlayed: played, playTime: duration,
                           customConfig: false, compat: -1, compatIssue: 0)
        }
    }
}

/// A Switch game leaves the screen at once and is taken apart behind the library, which can take a few
/// seconds. No other game may start before it is done: they share the memory for code.
@MainActor
final class SwitchTeardown: ObservableObject {
    static let shared = SwitchTeardown()
    @Published private(set) var closing = false
    /// It never ended. Other systems may start all the same; another Switch game can't.
    private(set) var stuck = false
    private var turn = 0
    /// The game that starts next, by name
    @Published private(set) var waiting: String?
    private var next: (() -> Void)?

    private init() {
        NotificationCenter.default.addObserver(forName: Notification.Name("HinokiSwitchClosing"), object: nil, queue: .main) { note in
            let active = (note.object as? NSNumber)?.boolValue ?? false
            MainActor.assumeIsolated { SwitchTeardown.shared.changed(active) }
        }
    }

    func afterwards(_ title: String, _ action: @escaping () -> Void) {
        waiting = title
        next = action
    }

    private func changed(_ active: Bool) {
        turn += 1
        stuck = false
        closing = active
        guard active else {
            LibraryHost.model.reload() // the order of the games: this one was the last
            return proceed()
        }
        let mine = turn
        DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in
            guard let self, self.turn == mine, self.closing else { return }
            v3k_log_ui("A Switch game did not close within 20 seconds: the other systems go on without it (its last step is in eden_log.txt)")
            self.stuck = true
            self.closing = false
            self.proceed()
        }
    }

    private func proceed() {
        let action = next
        next = nil
        waiting = nil
        action?()
    }
}
