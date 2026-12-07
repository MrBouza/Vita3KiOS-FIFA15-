// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// DualSense touches while a game runs (Settings › Controls, on by default): the light bar takes the
// system's colour (PlayStation blue for PS Vita, red for 3DS) and the triggers get a light click at the
// start of their travel, since both systems' shoulder buttons are plain buttons, not analog triggers.
// Everything goes back to normal when the game ends. Other controllers are left alone.

import GameController
import UIKit

@MainActor
final class DualSenseExtras {
    static let shared = DualSenseExtras()

    static let key = "hinoki.dualSenseExtras"
    static var enabled: Bool { UserDefaults.standard.object(forKey: key) as? Bool ?? true }

    enum System { case vita, n3ds }

    private var system: System?
    /// Whether a controller was changed (only then is anything put back)
    private var applied = false
    private var observer: NSObjectProtocol?

    /// A game started: the DualSense (if any, or one connected later) gets the system's look and feel
    func gameStarted(_ system: System) {
        self.system = system
        if observer == nil {
            observer = NotificationCenter.default.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { DualSenseExtras.shared.apply() }
            }
        }
        apply()
    }

    /// The game ended: light bar and triggers as they were
    func gameEnded() {
        system = nil
        if let observer { NotificationCenter.default.removeObserver(observer) }
        observer = nil
        reset()
    }

    /// Turned on or off in Settings (a game may be running)
    func settingChanged() {
        if Self.enabled { apply() } else { reset() }
    }

    private func reset() {
        guard applied else { return }
        applied = false
        for controller in GCController.controllers() {
            guard let pad = controller.physicalInputProfile as? GCDualSenseGamepad else { continue }
            pad.leftTrigger.setModeOff()
            pad.rightTrigger.setModeOff()
            controller.light?.color = GCColor(red: 0.0, green: 0.2, blue: 1.0)
        }
    }

    private func apply() {
        guard Self.enabled, let system else { return }
        for controller in GCController.controllers() {
            guard let pad = controller.physicalInputProfile as? GCDualSenseGamepad else { continue }
            switch system {
            case .vita: controller.light?.color = GCColor(red: 0.0, green: 0.25, blue: 1.0)
            case .n3ds: controller.light?.color = GCColor(red: 0.9, green: 0.05, blue: 0.1)
            }
            // a light, short resistance where the press registers: a click, not a long pull
            applied = true
            pad.leftTrigger.setModeFeedbackWithStartPosition(0.15, resistiveStrength: 0.35)
            pad.rightTrigger.setModeFeedbackWithStartPosition(0.15, resistiveStrength: 0.35)
        }
    }
}
