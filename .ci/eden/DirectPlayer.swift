// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

/// A launch from Hinoki never visits the settings navigation stack.
struct DirectPlayer: View {
    let path: String
    @EnvironmentObject private var session: EmulatorSession
    @StateObject private var library = GameLibrary()
    @State private var attempted = false
    @State private var problem: String?

    private func leave() {
        NotificationCenter.default.post(name: Notification.Name("HinokiSwitchExit"), object: nil)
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
            guard let game = library.games.first(where: { $0.url.standardizedFileURL.path == target }) else {
                problem = "The file is unavailable. Import it again from Files."
                return
            }
            session.start(game)
            if session.jitRefusal != nil { problem = "Enable JIT for Hinoki and reopen this game." }
        }
        .onChange(of: session.phase) { phase in
            if attempted && phase == .idle { leave() }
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
