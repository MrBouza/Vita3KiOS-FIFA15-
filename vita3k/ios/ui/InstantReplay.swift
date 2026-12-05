// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// Instant replay: while a game runs, iOS keeps the last moments of the screen in a rolling buffer
// (ReplayKit clip buffering, done by the system, no frames pass through Hinoki). "Save clip" in the
// game menu writes the last 30 seconds to a video and offers to share or save it.

import ReplayKit
import UIKit

@MainActor
final class InstantReplay {
    static let shared = InstantReplay()

    static let key = "hinoki.instantReplay"
    /// Off unless turned on: buffering costs a little battery
    static var enabled: Bool { UserDefaults.standard.bool(forKey: key) && !GamePerformanceProfile.travelMode }

    private(set) var buffering = false
    private var exporting = false

    /// A game is on screen
    func gameStarted() {
        guard Self.enabled, !buffering else { return }
        let recorder = RPScreenRecorder.shared()
        guard recorder.isAvailable else {
            v3k_log_ui("Instant replay: screen recording isn't available")
            return
        }
        recorder.isMicrophoneEnabled = false
        recorder.startClipBuffering { error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    if let error {
                        v3k_log_ui("Instant replay: could not start (\(error.localizedDescription))")
                        self.buffering = false
                    } else {
                        v3k_log_ui("Instant replay: buffering")
                        self.buffering = true
                    }
                }
            }
        }
        buffering = true
    }

    /// The game closed (or the setting was turned off)
    func gameEnded() {
        guard buffering else { return }
        buffering = false
        RPScreenRecorder.shared().stopClipBuffering { _ in }
    }

    /// Writes the last 30 seconds and offers to share or save them. `message` shows a short note over the game.
    func saveClip(message: @escaping (String) -> Void) {
        guard Self.enabled else {
            message(L("Turn on Instant replay in Settings to save clips"))
            return
        }
        guard buffering, !exporting else {
            message(exporting ? L("Saving the clip...") : L("Instant replay is starting, try again in a moment"))
            if !buffering { gameStarted() }
            return
        }
        exporting = true
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("Hinoki clip \(stamp).mp4")
        try? FileManager.default.removeItem(at: url)
        message(L("Saving the last 30 seconds..."))
        RPScreenRecorder.shared().exportClip(to: url, duration: 30) { error in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.exporting = false
                    if let error {
                        v3k_log_ui("Instant replay: export failed (\(error.localizedDescription))")
                        message(L("Could not save the clip"))
                        return
                    }
                    Self.share(url)
                }
            }
        }
    }

    private static func share(_ url: URL) {
        guard let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              var top = scene.windows.first(where: \.isKeyWindow)?.rootViewController ?? scene.windows.first?.rootViewController else { return }
        while let presented = top.presentedViewController { top = presented }
        let sheet = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        sheet.popoverPresentationController?.sourceView = top.view
        sheet.popoverPresentationController?.sourceRect = CGRect(x: top.view.bounds.midX, y: top.view.bounds.midY, width: 1, height: 1)
        top.present(sheet, animated: true)
    }
}
