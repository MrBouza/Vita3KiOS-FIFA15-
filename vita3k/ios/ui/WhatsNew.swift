import SwiftUI

/// "What's new": shown once after Hinoki is updated (not on a fresh install), and from Settings › About.
/// The highlights for each version live here; the full notes are on the release page.
@MainActor
enum WhatsNew {
    struct Item: Identifiable {
        let symbol: String
        let title: String
        let detail: String
        var id: String { title }
    }

    private static let seenKey = "hinoki.whatsNew.seen"
    static let releasesPage = URL(string: "https://oledz-i.github.io/Hinoki/releases.html")!

    static var version: String { Updater.currentVersion }

    /// Which highlights this build shows: its major.minor (2.0.1 shows 2.0's). A test build (version
    /// 1.0.0) shows the newest ones
    static var currentKey: String {
        let key = version.split(separator: ".").prefix(2).joined(separator: ".")
        if highlights[key] != nil || Updater.isReleaseBuild { return key }
        return highlights.keys.max { Updater.compareVersions($0, $1) < 0 } ?? key
    }

    static func items(for key: String? = nil) -> [Item] {
        highlights[key ?? currentKey] ?? []
    }

    static let highlights: [String: [Item]] = [
        "2.0": [
            Item(symbol: "square.and.arrow.down.on.square.fill", title: "Save states",
                 detail: "Experimental: save a PS Vita game at any moment and come back to it later, with six slots per game and an undo for the last load. Open the game menu and choose Save state."),
            Item(symbol: "square.stack.3d.forward.dottedline.fill", title: "Frame generation",
                 detail: "Experimental: 30 FPS PS Vita games can be shown at 60, with an in-between frame made from the two latest ones. Turn it on per game, or from the game menu."),
            Item(symbol: "sparkle.magnifyingglass", title: "MetalFX upscaling",
                 detail: "Apple's own upscaler is a new screen filter: a sharper picture on the big screen of your iPhone or iPad."),
            Item(symbol: "arrow.down.circle.fill", title: "Firmware in one tap",
                 detail: "Hinoki downloads the PS Vita firmware and font package straight from PlayStation and installs them. No more hunting for PUP files."),
            Item(symbol: "person.3.fill", title: "Community compatibility",
                 detail: "Every game's page shows how it runs for other players, from the reports on Hinoki's website."),
            Item(symbol: "square.and.pencil", title: "Report how it runs",
                 detail: "One tap opens the report form with the game, your device, iOS, Hinoki's version and your settings already filled in."),
            Item(symbol: "wand.and.stars", title: "Settings players recommend",
                 detail: "When someone got a game running well, use their settings for that game in one tap."),
            Item(symbol: "cpu", title: "Newer cores",
                 detail: "The PS Vita core picks up the latest fixes, including blur and bloom that look right at higher resolutions, and the 3DS core is on Azahar 2127.1."),
            Item(symbol: "sparkles", title: "And more",
                 detail: "This screen after every update, a setup check that fixes firmware for you, and lots of small fixes."),
        ],
    ]

    /// After an update, once. A fresh install (nothing played or set up yet) just remembers it
    static func shouldShow(model: LibraryModel) -> Bool {
        let key = currentKey
        guard !items(for: key).isEmpty else { return false }
        guard let seen = UserDefaults.standard.string(forKey: seenKey) else {
            let returning = !model.apps.isEmpty || model.hasFirmware
            if !returning { markSeen() }
            return returning
        }
        return Updater.compareVersions(key, seen) > 0
    }

    static func markSeen() {
        UserDefaults.standard.set(currentKey, forKey: seenKey)
    }
}

struct WhatsNewView: View {
    var key = WhatsNew.currentKey
    /// shown inside Settings (a pushed page) rather than as a sheet
    var pushed = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if pushed {
            content
        } else {
            NavigationStack { content }
                .onDisappear { WhatsNew.markSeen() }
        }
    }

    private var content: some View {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("What's new").font(.largeTitle.weight(.bold))
                        Text(String(format: L("Hinoki %@"), key)).font(.title3).foregroundStyle(.secondary)
                    }
                    ForEach(WhatsNew.items(for: key)) { item in
                        HStack(alignment: .top, spacing: 16) {
                            Image(systemName: item.symbol)
                                .font(.title2)
                                .foregroundStyle(Theme.accentGradient)
                                .frame(width: 34)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(LocalizedStringKey(item.title)).font(.headline)
                                Text(LocalizedStringKey(item.detail)).font(.subheadline).foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                    }
                    Link(destination: WhatsNew.releasesPage) {
                        Label("Every release's notes", systemImage: "safari")
                    }
                    .font(.subheadline)
                }
                .padding(24)
                .frame(maxWidth: 560, alignment: .leading)
                .frame(maxWidth: .infinity)
            }
            .safeAreaInset(edge: .bottom) {
                if !pushed {
                    Button {
                        dismiss()
                    } label: {
                        Text("Continue").font(.headline).frame(maxWidth: 420).padding(.vertical, 6)
                    }
                    .buttonStyle(.borderedProminent)
                    .padding()
                }
            }
    }
}
