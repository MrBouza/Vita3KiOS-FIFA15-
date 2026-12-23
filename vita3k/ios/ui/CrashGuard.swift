import Foundation

// Crash Guard: when a PS Vita game crashed in its last session, the next time it is started the player
// can start it safely: on Vulkan, without frame generation, mods or a save state, and (when it crashed
// while starting) with its shader cache rebuilt, the usual cause of a game that crashes at boot after
// an update. Asked once per crash; a session that ends normally clears it. A Switch game starts in
// Compatibility mode instead, without MetalFX, frame generation or mods.
enum CrashGuard {
    private static let runningKey = "hinoki.crashGuard.running"
    private static let startedKey = "hinoki.crashGuard.started"
    private static let aliveKey = "hinoki.crashGuard.alive"
    private static func crashKey(_ titleId: String) -> String { "hinoki.crashGuard.crash.\(titleId)" }

    struct Crash: Codable {
        var count: Int
        var at: Date
        /// it crashed within the first minute (while starting)
        var early: Bool
    }

    struct Prompt: Identifiable {
        let app: GameApp
        let stateSlot: Int?
        let skipMods: Bool
        let crash: Crash
        var id: String { app.titleId }
    }

    private static var heartbeat: Timer?

    /// A PS Vita or Switch game starts
    static func gameStarted(_ titleId: String) {
        let defaults = UserDefaults.standard
        let now = Date().timeIntervalSince1970
        defaults.set(titleId, forKey: runningKey)
        defaults.set(now, forKey: startedKey)
        defaults.set(now, forKey: aliveKey)
        heartbeat?.invalidate()
        heartbeat = Timer.scheduledTimer(withTimeInterval: 10, repeats: true) { _ in
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: aliveKey)
        }
    }

    /// Back in the library: the game ended normally
    static func gameEnded() {
        heartbeat?.invalidate()
        heartbeat = nil
        let defaults = UserDefaults.standard
        if let titleId = defaults.string(forKey: runningKey) {
            defaults.removeObject(forKey: crashKey(titleId))
        }
        defaults.removeObject(forKey: runningKey)
    }

    /// A crash report of the last session was found: the game that was running then crashed
    static func noteCrash() {
        let defaults = UserDefaults.standard
        guard let titleId = defaults.string(forKey: runningKey) else { return }
        defaults.removeObject(forKey: runningKey)
        let started = defaults.double(forKey: startedKey)
        let alive = defaults.double(forKey: aliveKey)
        let early = started > 0 && alive - started < 60
        var crash = pending(titleId) ?? Crash(count: 0, at: Date(), early: early)
        crash.count += 1
        crash.at = Date()
        crash.early = early
        if let data = try? JSONEncoder().encode(crash) {
            defaults.set(data, forKey: crashKey(titleId))
        }
        v3k_log_ui("Crash Guard: \(titleId) crashed (\(early ? "while starting" : "while playing"), \(crash.count) in a row)")
    }

    /// The crash to ask about before this game starts (in the last week), if any
    static func pending(_ titleId: String) -> Crash? {
        guard let data = UserDefaults.standard.data(forKey: crashKey(titleId)),
              let crash = try? JSONDecoder().decode(Crash.self, from: data) else { return nil }
        if Date().timeIntervalSince(crash.at) > 7 * 24 * 3600 {
            UserDefaults.standard.removeObject(forKey: crashKey(titleId))
            return nil
        }
        return crash
    }

    /// The player chose how to start: not asked again until the next crash
    static func answered(_ titleId: String) {
        UserDefaults.standard.removeObject(forKey: crashKey(titleId))
    }

    static func message(for crash: Crash, isSwitch: Bool = false) -> String {
        var text = isSwitch
            ? L("A safe start uses Compatibility mode, which is slower, and turns off MetalFX, frame generation and mods for this launch. Your settings stay as they are.")
            : crash.early
            ? L("It crashed while starting. A safe start uses Vulkan, turns off frame generation and mods for this launch, and rebuilds its shader cache.")
            : L("A safe start uses Vulkan and turns off frame generation and mods for this launch. Your settings stay as they are.")
        if crash.count > 1 {
            text += "\n\n" + String(format: L("It crashed %lld times in a row."), crash.count)
        }
        return text
    }
}
