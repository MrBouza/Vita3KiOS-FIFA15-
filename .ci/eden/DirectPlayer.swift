// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// A launch from Hinoki never visits the settings navigation stack.
struct DirectPlayer: View {
    let path: String
    @EnvironmentObject private var session: EmulatorSession
    @State private var attempted = false
    @State private var problem: String?
    @State private var left = false
    @State private var leaving = false

    private func leave() {
        guard !left else { return }
        left = true
        NotificationCenter.default.post(name: Notification.Name("HinokiSwitchExit"), object: nil)
    }

    /// The question "Stop game?" is still on its way out. Closing the screen under it can leave the
    /// library without word that the player is gone.
    private func leaveSoon() {
        guard !leaving else { return }
        leaving = true
        Task {
            try? await Task.sleep(nanoseconds: 450_000_000)
            leave()
        }
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let problem {
                notice(problem)
            } else if case .failed(let reason) = session.phase {
                notice(reason)
            } else if session.phase == .running || session.phase == .starting {
                EmulationView()
            } else {
                ProgressView(session.phase == .stopping ? "Closing game…" : "Starting game…")
            }
        }
        .task {
            guard !attempted else { return }
            attempted = true
            let target = URL(fileURLWithPath: path).standardizedFileURL.path
            guard let game = GameLibrary.resolveLaunch(target) else {
                problem = "Reconnect the drive and retry. If the game moved, select it again in Files."
                return
            }
            session.start(game)
            if session.jitRefusal != nil { problem = "Enable JIT for Hinoki and reopen this game." }
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("HinokiSwitchPicked"))) { note in
            // Picked in the HOME Menu: starts like any game of the library, with its own settings
            guard session.phase == .running, session.pendingTitle == nil, let file = note.object as? String else { return }
            guard let game = GameLibrary.resolveLaunch(URL(fileURLWithPath: file).standardizedFileURL.path) else {
                problem = "Reconnect the drive and retry. If the game moved, select it again in Files."
                return
            }
            session.pendingTitle = game
            session.stop()
        }
        .onChange(of: session.phase) { phase in
            guard attempted else { return }
            // Another title picked in the HOME Menu starts here once this one is gone. Otherwise back to
            // the library at once: the rest of the closing needs no screen.
            if phase == .stopping, session.pendingTitle == nil { leaveSoon() }
            if phase == .idle {
                if let next = session.pendingTitle {
                    session.pendingTitle = nil
                    session.start(next)
                } else {
                    leaveSoon()
                }
            }
        }
    }

    private func notice(_ text: String) -> some View {
        VStack(spacing: 18) {
            Text("Couldn’t start game").font(.headline)
            Text(text).multilineTextAlignment(.center)
            Button("Return to LiveArea") {
                if session.phase == .idle { leave() }
                else { session.stop() }
            }.buttonStyle(.borderedProminent)
        }.padding(32)
    }
}
