// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Automatic checkpoints (PS Vita): while a game is played, Hinoki writes a checkpoint (the same two
// slots Save & Quit uses, the older one is replaced) every few minutes of play, and when the player
// pauses. If the game is cut short, the next launch offers to resume from the newest one
// (ResumeAfterInterruption, below), so little is lost, as with the PS Vita's sleep.
//
// A save holds the game still only while its memory is copied. Only play time counts (not time paused, in a menu or
// away from the app), and a save the game refuses for now (a video, an online connection, a system
// dialog, the keyboard) is tried again a little later, without telling the player.

import UIKit

@MainActor
final class AutoCheckpoint {
    static let shared = AutoCheckpoint()

    nonisolated static let enabledKey = "v3k.autoCheckpoint"
    nonisolated static let minutesKey = "v3k.autoCheckpoint.minutes"
    nonisolated static let intervalChoices = [2, 5, 10, 15]

    nonisolated static var enabled: Bool { UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true }
    nonisolated static var minutes: Int {
        let value = UserDefaults.standard.integer(forKey: minutesKey)
        return intervalChoices.contains(value) ? value : 5
    }

    /// A pause saves only if at least this much was played since the last checkpoint
    private static let minimumPlayBeforePauseSave: TimeInterval = 60
    /// After a refusal: try again after this much more play (longer once refusals keep coming)
    private static let retryAfterRefusal: TimeInterval = 30
    /// "Checkpoint saved" is shown for the first few, so a short hold has an explanation
    private static let toastsShownKey = "v3k.autoCheckpoint.toastsShown"
    private static let toastsToShow = 3

    /// The session the counters belong to (VitaSession.startedAt): new controls for the same game keep them
    private var session: Date?
    /// Play since the last checkpoint (or since the game started)
    private var played: TimeInterval = 0
    /// No new try before this much play (after a refusal)
    private var nextTry: TimeInterval = 0
    private var refusalsInARow = 0
    private var lastTick: TimeInterval?
    private(set) var saving = false
    /// The game stands still for a checkpoint right now (the file is written after that, while it runs)
    private(set) var holding = false

    private init() {}

    private func syncSession() {
        guard session != VitaSession.startedAt else { return }
        session = VitaSession.startedAt
        played = 0
        nextTry = 0
        refusalsInARow = 0
        lastTick = nil
        saving = false
        holding = false
    }

    /// Called by the touch controls about ten times a second. playing: the game runs on screen (not
    /// paused, no menu or sheet over it, the app active). Returns true when a checkpoint is due now.
    func tick(playing: Bool) -> Bool {
        syncSession()
        let now = ProcessInfo.processInfo.systemUptime
        defer { lastTick = now }
        guard Self.enabled, let last = lastTick, playing, !saving else { return false }
        // A long gap (the app was suspended, the timer was held) is not play
        played += min(now - last, 1)
        return played >= TimeInterval(Self.minutes * 60) && played >= nextTry
    }

    /// The player paused: worth a checkpoint if they played for a while since the last one
    var dueOnPause: Bool {
        syncSession()
        return Self.enabled && !saving && played >= Self.minimumPlayBeforePauseSave && played >= nextTry
    }

    /// Writes a checkpoint. The game is held (game menu pause reason) only while its memory is copied, or
    /// until the end on a device without room for the copy. released runs when it can go on (always, before
    /// done); done when the file is written, with whether it worked and whether to show "Checkpoint saved".
    func save(released: @escaping () -> Void, done: @escaping (_ saved: Bool, _ showToast: Bool) -> Void) {
        syncSession()
        guard !saving, let titleId = VitaSession.titleId, !titleId.isEmpty,
              UIApplication.shared.applicationState == .active, !v3k_savestate_busy() else {
            // Not now (another state operation, the app leaving): a little later, not at every tick
            if !saving { nextTry = played + 10 }
            released()
            done(false, false)
            return
        }
        saving = true
        let startedFor = session
        var heldAt: TimeInterval?
        var took = 0
        var letGo = false
        let release = { [weak self] in
            guard !letGo else { return }
            letGo = true
            if let heldAt {
                v3k_set_game_paused(2, false)
                took = Int((ProcessInfo.processInfo.systemUptime - heldAt) * 1000)
            }
            if let self, self.session == startedFor { self.holding = false }
            released()
        }
        // Paused and put away right after: iOS lets the file be finished
        var background = UIBackgroundTaskIdentifier.invalid
        let endBackground = {
            guard background != .invalid else { return }
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
        background = UIApplication.shared.beginBackgroundTask(withName: "Checkpoint", expirationHandler: endBackground)
        SaveStates.saveCheckpointBehind(titleId, hold: { [weak self] in
            // (getting ready took a moment: the app may have left, or the game ended)
            guard let self, UIApplication.shared.applicationState == .active, VitaSession.startedAt == startedFor else { return false }
            self.holding = true
            heldAt = ProcessInfo.processInfo.systemUptime
            v3k_set_game_paused(2, true)
            return true
        }, captured: release) { [weak self] failure in
            release()
            endBackground()
            guard let self else { return }
            guard self.session == startedFor else { return } // the game changed meanwhile
            self.saving = false
            if let failure {
                self.refusalsInARow += 1
                // Something that lasts (online play, a long video): stop trying so often
                let wait = self.refusalsInARow >= 3 ? TimeInterval(Self.minutes * 60) : Self.retryAfterRefusal
                self.nextTry = self.played + wait
                v3k_log_ui("Auto checkpoint: not saved (\(failure)), trying again after \(Int(wait)) s of play")
                done(false, false)
                return
            }
            v3k_log_ui("Auto checkpoint: saved after \(Int(self.played)) s of play, the game held for \(took) ms")
            self.played = 0
            self.nextTry = 0
            self.refusalsInARow = 0
            let shown = UserDefaults.standard.integer(forKey: Self.toastsShownKey)
            if shown < Self.toastsToShow { UserDefaults.standard.set(shown + 1, forKey: Self.toastsShownKey) }
            done(true, shown < Self.toastsToShow)
        }
    }
}

// MARK: - Resume after an interruption

/// Remembers which PS Vita game is running, so the next launch knows when a session was cut short while
/// it was being played (a crash, iOS closing the app for memory) and can offer the newest checkpoint.
///
/// Many players quit by swiping Hinoki away, and don't want to be asked every time. iOS says so
/// (willTerminate) when that's done straight from the game. It says nothing once the app was suspended in the
/// background: a swipe and iOS needing the memory look the same then, so nothing is asked either. The
/// checkpoint can still be resumed from the library.
enum ResumeAfterInterruption {
    private static let key = "v3k.liveSession"

    struct Offer: Identifiable {
        let app: GameApp
        let checkpoint: SaveStates.Slot
        var id: String { app.titleId }
    }

    /// How the app was when last heard of
    enum Ending: String {
        case playing, background, closedByPlayer
        /// Only a game that stopped while it was on screen, unannounced, was really interrupted
        var interrupted: Bool { self == .playing }
    }

    /// A PS Vita game is starting
    @MainActor
    static func gameStarted(titleId: String, at date: Date) {
        UserDefaults.standard.set(["titleId": titleId, "startedAt": date.timeIntervalSince1970,
                                   "ending": Ending.playing.rawValue], forKey: key)
        observe()
    }

    @MainActor private static var observing = false
    @MainActor
    private static func observe() {
        guard !observing else { return }
        observing = true
        let endings: [(Notification.Name, Ending)] = [
            (UIApplication.didEnterBackgroundNotification, .background),
            (UIApplication.willEnterForegroundNotification, .playing),
            (UIApplication.willTerminateNotification, .closedByPlayer),
        ]
        for (name, ending) in endings {
            // (no queue: written before the notification returns, the app may be gone right after)
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { _ in note(ending) }
        }
    }

    /// Nothing to note between games: the record is only there while one runs
    static func note(_ ending: Ending) {
        guard var record = UserDefaults.standard.dictionary(forKey: key) else { return }
        record["ending"] = ending.rawValue
        UserDefaults.standard.set(record, forKey: key)
        if ending != .playing { UserDefaults.standard.synchronize() }
    }

    /// The library is shown: after a game that returned to it normally there's nothing to offer. At the
    /// first show of a launch, a session still recorded never ended: offer its newest checkpoint if it was
    /// interrupted (see above) and the checkpoint was written during that session.
    static func libraryShown(firstShow: Bool, apps: [GameApp]) -> Offer? {
        defer { UserDefaults.standard.removeObject(forKey: key) }
        guard firstShow, AutoCheckpoint.enabled,
              let record = UserDefaults.standard.dictionary(forKey: key),
              let titleId = record["titleId"] as? String,
              let startedAt = record["startedAt"] as? Double,
              Ending(rawValue: record["ending"] as? String ?? "")?.interrupted ?? true,
              let app = apps.first(where: { $0.titleId == titleId && !$0.is3DS }),
              let newest = SaveStates.checkpoints(for: app).first,
              let savedAt = newest.info?.savedAt,
              savedAt >= startedAt.rounded(.down) else { return nil }
        // A checkpoint older than the session (the session started from it and never made a new one) is
        // not offered: it may be what made the game crash, and Continue Playing still has it
        v3k_log_ui("Resume: \(titleId) didn't end normally last time, offering its checkpoint")
        return Offer(app: app, checkpoint: newest)
    }

    static func message(_ offer: Offer) -> String {
        let when = SaveStates.dateText(offer.checkpoint.info?.savedAt ?? 0)
        return String(format: L("%@ stopped unexpectedly last time. Resume from the checkpoint saved %@?"),
                      offer.app.title, when)
    }
}
