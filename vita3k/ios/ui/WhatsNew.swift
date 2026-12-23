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
        // a patch release with highlights of its own shows those
        if highlights[version] != nil { return version }
        let key = version.split(separator: ".").prefix(2).joined(separator: ".")
        if highlights[key] != nil || Updater.isReleaseBuild { return key }
        return highlights.keys.max { Updater.compareVersions($0, $1) < 0 } ?? key
    }

    static func items(for key: String? = nil) -> [Item] {
        highlights[key ?? currentKey] ?? []
    }

    static let highlights: [String: [Item]] = [
        "3.0": [
            Item(symbol: "gamecontroller.fill", title: "Nintendo Switch games",
                 detail: "Experimental: play your own Nintendo Switch games in Hinoki, with the HOME Menu, mods, frame generation and MetalFX. It needs an iPhone XS, XR or newer, and works best on phones with more memory."),
            Item(symbol: "cpu.fill", title: "Native Metal for PS Vita",
                 detail: "Experimental: a new renderer that talks to your GPU directly, without MoltenVK in between. Frame generation and MetalFX work on it too. Choose it in Settings › Graphics or for each game; Vulkan stays available."),
            Item(symbol: "icloud.fill", title: "Safer cloud saves",
                 detail: "Hinoki now asks before it replaces a save it isn't sure about, for example on a new iPhone. Replaced saves are kept, and you can have them back in Settings › Cloud saves."),
            Item(symbol: "clock.arrow.circlepath", title: "Automatic checkpoints",
                 detail: "PS Vita games save a checkpoint every few minutes of play. If iOS closes Hinoki or it crashes, you can resume from there. Change it in Settings under Save states."),
            Item(symbol: "shield.lefthalf.filled", title: "Crash Guard",
                 detail: "When a game crashed last time, Hinoki offers a safe start: Vulkan, no frame generation or mods, and a fresh shader cache if it crashed while starting."),
            Item(symbol: "bolt.fill", title: "Shaders ready before you need them",
                 detail: "On Metal, the shaders a game used before are prepared in the background while it starts, so new scenes show up whole, without hitches."),
            Item(symbol: "flag.checkered", title: "Session Recap",
                 detail: "Come back from a game to a card that says how it went: time played, frame rate, hitches, battery used and how warm your phone got. Each game keeps its last one."),
            Item(symbol: "wand.and.stars", title: "Fixes in one tap",
                 detail: "When a session clearly shows what would help, like async shaders, a lower resolution or the renderer that ran the game faster, the recap offers it for that game."),
            Item(symbol: "hand.wave.fill", title: "A warmer welcome",
                 detail: "A checklist on the empty library, a hint for the game menu in your first game, and a warning before you play when your phone is almost full."),
            Item(symbol: "gauge.with.dots.needle.67percent", title: "An honest performance overlay",
                 detail: "The resolution a game is really drawn at and the size it reaches your screen, frame rates that start right, and frame pacing on Metal too."),
            Item(symbol: "speaker.wave.2.fill", title: "Sturdier sound",
                 detail: "Damaged game audio no longer crashes, and games that stop sounds from inside their own audio no longer freeze."),
            Item(symbol: "bolt.horizontal.fill", title: "Smoother loading",
                 detail: "A fix in a library several games ship with keeps loading from stalling behind a finished job."),
            Item(symbol: "checkmark.seal.fill", title: "Closer to a real PS Vita",
                 detail: "Dozens of fixes in the core: textures, transfers, sound, video and system dialogs now behave more like they do on the console."),
        ],
        "2.0": [
            Item(symbol: "square.and.arrow.down.on.square.fill", title: "Save states",
                 detail: "Experimental: save a PS Vita game at any moment and come back to it later, with six slots per game and an undo for the last load. Open the game menu and choose Save state."),
            Item(symbol: "speedometer", title: "A smoother 3DS",
                 detail: "The native Metal renderer keeps every frame in step with your screen, for smoother play and fewer hitches."),
            Item(symbol: "square.stack.3d.forward.dottedline.fill", title: "Frame generation",
                 detail: "Experimental: 30 FPS games on PS Vita and 3DS can be shown at 60 with an in-between frame, and it now holds steady when a frame runs late."),
            Item(symbol: "sparkle.magnifyingglass", title: "MetalFX upscaling",
                 detail: "Apple's own upscaler, for PS Vita and 3DS games: a sharper picture on the big screen of your iPhone or iPad."),
            Item(symbol: "captions.bubble.fill", title: "Live translation",
                 detail: "Subtitles in your language over any game, and Translate screen reads the whole screen in one tap. Needs iOS 18."),
            Item(symbol: "paintpalette.fill", title: "Two new themes",
                 detail: "Sunflower Fields and Forest Glade: animated home screens with their own music, next to new shape themes and menu music."),
            Item(symbol: "record.circle", title: "Instant replay",
                 detail: "Keep the last 30 seconds of play and save them as a clip."),
            Item(symbol: "gamecontroller.fill", title: "Controls your way",
                 detail: "Turbo and sticky buttons, controls for each game, game speed, and a DualSense touchpad as the front or rear touch."),
            Item(symbol: "ipad.and.iphone", title: "Handoff and Spotlight",
                 detail: "Open the game you're playing on your other device, and launch any game from Spotlight search."),
            Item(symbol: "arrow.down.circle.fill", title: "Firmware in one tap",
                 detail: "Hinoki downloads the PS Vita firmware and font package straight from PlayStation and installs them. No more hunting for PUP files."),
            Item(symbol: "person.3.fill", title: "Community compatibility",
                 detail: "Every game's page shows how it runs for other players, from the reports on Hinoki's website."),
            Item(symbol: "wand.and.stars", title: "Settings players recommend",
                 detail: "When someone got a game running well, use their settings for that game in one tap."),
            Item(symbol: "sparkles", title: "And more",
                 detail: "JIT doctor, travel mode, stereoscopic 3D, camera and microphone for 3DS games, newer PS Vita and 3DS cores, and lots of fixes."),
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
            CompatNavigationStack { content }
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
