// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UIKit
import GameController

extension Notification.Name {
    static let hkQuick = Notification.Name("HinokiSwitchMenu")
}

struct EmulationView: View {
    @EnvironmentObject private var session: EmulatorSession
    @AppStorage("eden.showRate") private var showRate = false
    @State private var menu = false
    @State private var started = Date()
    @State private var tool: SwitchTool?
    @State private var editing = false
    @State private var quitting = false
    @State private var stats = false
    @State private var controlsID = 0
    @State private var offset = CGSize.zero
    @State private var monitorWasOn = false
    @State private var battery = ""
    @State private var ram = ""
    @State private var thermal = ""
    @State private var initialLevel: Float?
    @State private var lastLevel: Float?
    @State private var drain = ""
    @State private var clock = Date()
    @State private var prompt: UInt32 = 0
    @State private var nextSample: TimeInterval = 0
    @State private var pictureUp = false
    private let pulse = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

    private func resetDrain() {
        initialLevel = nil
        lastLevel = nil
        drain = ""
    }

    private func sample() {
        let device = UIDevice.current
        let level = device.batteryLevel
        let now = Date()
        battery = level < 0 ? "—" : String(format: "%.0f%%", level * 100)
        if level < 0 || device.batteryState != .unplugged || level > (lastLevel ?? level) {
            initialLevel = nil
            drain = device.batteryState == .charging ? "Charging" : ""
        } else if let start = initialLevel {
            let elapsed = now.timeIntervalSince(clock)
            let lost = max(0, start - level)
            drain = elapsed >= 90 && lost > 0 ? String(format: "~%.1f%%/h", Double(lost)*360000/elapsed) : "Measuring"
        } else {
            initialLevel = level
            clock = now
            drain = "Measuring"
        }
        lastLevel = level
        ram = String(format: "%.2f GB", Double(HKFootprint()) / 1e9)
        if HKLoan() > 0 { ram += " · " + String(HKLoan() >> 20) + " MiB mapped" }
        if HKCompact() { ram += " · Compact" }
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "Nominal"
        case .fair: thermal = "Fair"
        case .serious: thermal = "Hot"
        case .critical: thermal = "Critical"
        @unknown default: thermal = "—"
        }
    }

    private var statsText: String {
        let memoryLine = "\(ram) RAM · \(thermal)"
        let batteryLine = "\(battery) \(drain)"
        return [session.rateDescription, memoryLine, batteryLine].joined(separator: "\n")
    }

    private func toggleMenu() {
        guard session.isRunning, prompt == 0, HKPromptID() == 0 else { return }
        guard tool == nil, !editing, !quitting, !stats else { return }
        if !menu {
            HKMenuPause(true)
            EdenInputMixer.shared.releaseAll()
            HardwareControllerInput.shared.clearExtra()
            sample()
        }
        menu.toggle()
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MetalSurface().ignoresSafeArea()
            if !menu && prompt == 0 { OnScreenControlLayer().id(controlsID).ignoresSafeArea() }
            VStack(spacing: 3) {
                Button(action: toggleMenu) {
                    Image(systemName: "house.fill").font(.headline)
                        .frame(width: 42, height: 26)
                        .background(.black.opacity(0.65), in: Capsule())
                        .foregroundColor(.white).frame(width: 46,height: 44).contentShape(Rectangle())
                }.accessibilityLabel("Pause and open game menu")
                if showRate {
                    VStack(alignment: .leading, spacing: 4) {
                        Label(session.rateDescription, systemImage: "speedometer")
                        HStack {
                            Label(ram, systemImage: "memorychip")
                            Label(thermal, systemImage: "thermometer.medium")
                                .foregroundColor(thermal == "Nominal" ? .green : .orange)
                        }
                        HStack {
                            Label(battery, systemImage: "battery.75percent")
                            Text(drain).foregroundColor(.cyan)
                        }
                    }.font(.caption.bold().monospacedDigit()).foregroundColor(.white)
                        .padding(9).background(.black.opacity(0.72), in: RoundedRectangle(cornerRadius: 14))
                        .offset(offset).gesture(DragGesture().onEnded { v in
                            let size = EdenMetalLayerView.shared.bounds.size
                            let edge = max(0, size.width / 2 - 125)
                            offset = CGSize(width: min(edge,max(-edge,offset.width + v.translation.width)),
                                            height: max(0,min(size.height - 160,offset.height + v.translation.height)))
                        })
                }
                Spacer()
            }
            if menu, let game = session.currentGame {
                SwitchMenuSurface(game:game, started:started, fps:session.rateDescription, command:perform)
                    .frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
            }
            if !pictureUp || session.phase == .stopping, let game = session.currentGame {
                // Touches pass through: the HOME button under it still works
                SwitchLaunchScreen(game: game, closing: session.phase == .stopping)
                    .allowsHitTesting(false).transition(.opacity)
            }
            if prompt != 0 {
                SwitchKeyboard(token: prompt) { prompt = 0 }.id(prompt)
            }
        }
        .statusBarHidden(true)
        .task { await session.startWhenVisible() }
        .onAppear {
            monitorWasOn = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            HardwareControllerInput.shared.setInterrupted(UIApplication.shared.applicationState != .active)
            HardwareControllerInput.shared.start()
            sample()
        }
        .onDisappear {
            HardwareControllerInput.shared.stop()
            EdenInputMixer.shared.releaseAll()
            UIDevice.current.isBatteryMonitoringEnabled = monitorWasOn
        }
        .onReceive(NotificationCenter.default.publisher(for: .hkQuick)) { _ in toggleMenu() }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            HardwareControllerInput.shared.setInterrupted(false)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            HardwareControllerInput.shared.setInterrupted(true)
            EdenInputMixer.shared.releaseAll()
            HardwareControllerInput.shared.clearExtra()
            controlsID &+= 1
            resetDrain()
        }
        .onChange(of: showRate) { enabled in
            resetDrain()
            if enabled { sample() }
        }
        .onReceive(pulse) { _ in
            // The game's first frames are on screen (or it waits for text): fade into it
            if !pictureUp, session.isRunning, Date().timeIntervalSince(started) > 1,
               session.iterationsPerSecond > 0 || HKPromptID() != 0 || Date().timeIntervalSince(started) > 40 {
                withAnimation(.easeInOut(duration: 0.4)) { pictureUp = true }
            }
            guard session.isRunning, !menu, UIApplication.shared.applicationState == .active else { return }
            let next = HKPromptID()
            if next != prompt {
                EdenInputMixer.shared.releaseAll()
                HardwareControllerInput.shared.clearExtra()
                HardwareControllerInput.shared.updateMotion()
                prompt = next
            }
            if showRate {
                let now = ProcessInfo.processInfo.systemUptime
                if now >= nextSample {
                    nextSample = now + 1
                    sample()
                }
            }
        }
        .onChange(of: menu) { visible in
            if !visible {
                resetDrain()
                controlsID &+= 1
                EdenInputMixer.shared.releaseAll()
                HardwareControllerInput.shared.clearExtra()
                if session.isRunning { HKMenuPause(false) }
            }
            HardwareControllerInput.shared.updateMotion()
        }
        .sheet(item: $tool) { page in
            NavigationStack {
                Group {
                    switch page {
                    case .profile:
                        if let game = session.currentGame { SwitchProfile(id: game.profileID) }
                    case .mapping: SwitchMapping()
                    case .library: SwitchLaunchList().environmentObject(session)
                    }
                }
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { tool = nil } } }
            }.preferredColorScheme(.dark)
        }
        .fullScreenCover(isPresented: $editing) { SwitchLayoutEditor() }
        .confirmationDialog("Stop game and lose unsaved progress?", isPresented: $quitting, titleVisibility: .visible) {
            Button("Stop game", role: .destructive) { session.stop() }
        }
        .alert("Session stats", isPresented: $stats) {
            Button("Done",role:.cancel) {}
        } message: {
            Text(verbatim: statsText)
        }
    }

    private func perform(_ action: String) {
        switch action {
        case "home": HKHomeButton(); menu = false
        case "resume": menu = false
        case "layout": editing = true
        case "stop": quitting = true
        case "stats": sample(); stats = true
        default: tool = SwitchTool(rawValue:action)
        }
    }
}

/// Up while a game loads and while it closes, in place of a black screen
private struct SwitchLaunchScreen: View {
    let game: GameEntry
    let closing: Bool
    @State private var art: UIImage?

    var body: some View {
        ZStack {
            Color.black
            VStack(spacing: 14) {
                if let art {
                    Image(uiImage: art).resizable().scaledToFill()
                        .frame(width: 120, height: 120)
                        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                }
                Text(game.name).font(.headline).multilineTextAlignment(.center).lineLimit(2)
                HStack(spacing: 8) {
                    ProgressView().tint(.white)
                    Text(closing ? "Closing…" : "Loading…").font(.subheadline).foregroundColor(.white.opacity(0.6))
                }
            }.foregroundColor(.white).padding(32)
        }
        .ignoresSafeArea()
        .onAppear { art = UIImage(contentsOfFile: game.artwork) }
    }
}

private enum SwitchTool: String, Identifiable {
    case profile, mapping, library
    var id: String { rawValue }
}

private struct SwitchMenuSurface: UIViewRepresentable {
    let game: GameEntry
    let started: Date
    let fps: String
    let command: (String) -> Void

    func makeUIView(context: Context) -> UIView {
        let surface = UIView(frame: UIScreen.main.bounds)
        let filename = game.url.lastPathComponent
        let info: [String:Any] = [
            "command":command, "title":game.name, "started":started,
            "home":filename == "HOME.applet" || filename == "HOME-clean.applet",
            "icon":game.artwork, "profile":game.profileID, "fps":fps,
            "accuracy":HKHighRequired(),
            "pads":HardwareControllerInput.shared.playerNames.joined(separator:" · ")
        ]
        NotificationCenter.default.post(name:Notification.Name("HinokiSwitchQuickMenu"), object:surface, userInfo:info)
        if surface.subviews.isEmpty {
            // Older host with no quick menu observer. Never leave a paused guest stranded.
            let resume = UIButton(type:.system)
            resume.setTitle("Resume",for:.normal)
            resume.frame = CGRect(x:32,y:50,width:120,height:54)
            resume.backgroundColor = .black
            resume.addAction(UIAction { _ in command("resume") },for:.touchUpInside)
            surface.addSubview(resume)
        }
        return surface
    }
    func updateUIView(_ uiView: UIView, context: Context) {}
}

private struct SwitchLaunchList: View {
    @EnvironmentObject var session: EmulatorSession
    @StateObject private var library = GameLibrary()
    var body: some View {
        List {
            Section {
                ForEach(library.games) { game in
                    Button { session.pendingTitle = game; session.stop() } label: {
                        HStack {
                            if let image = UIImage(contentsOfFile: game.artwork) {
                                Image(uiImage:image).resizable().frame(width:44,height:44).cornerRadius(8)
                            }
                            Text(game.name)
                        }
                    }
                }
            } footer: { Text("Closes HOME and starts the selected file directly. Save any running game first.") }
        }.navigationTitle("Library")
    }
}

private struct SwitchKeyboard: View {
    let token: UInt32
    let done: () -> Void
    @State private var text = ""
    @FocusState private var editing: Bool
    private func value(_ key: UInt32) -> Int { Int(HKPromptValue(token,key,nil)) }
    private func string(_ key: UInt32) -> String {
        var units = [UInt16](repeating:0,count:2048)
        let n = units.withUnsafeMutableBufferPointer { HKPromptValue(token,key,$0.baseAddress) }
        return String(decoding: units.prefix(Int(n)),as:UTF16.self)
    }
    private func send(_ cancel: Bool) {
        let bytes = Array(text.utf16)
        bytes.withUnsafeBufferPointer { HKReply(token,$0.baseAddress, UInt32($0.count),cancel) }
        done()
    }
    var body: some View {
        let limit = value(4) == 0 ? 2048 : min(2048,value(4))
        let valid = text.utf16.count >= value(3) && text.utf16.count <= limit
        ZStack {
            Color.black.opacity(0.55).ignoresSafeArea()
            ScrollView {
                VStack(alignment:.leading,spacing:12) {
                    Text(string(1).isEmpty ? "Enter text" : string(1)).font(.headline)
                    if !string(2).isEmpty { Text(string(2)).font(.subheadline) }
                    Group {
                        if value(6) != 0 { SecureField("Text",text:$text) }
                        else { TextField("Text",text:$text) }
                    }.focused($editing).textFieldStyle(.roundedBorder)
                        .keyboardType(value(7) == 1 ? .numberPad : .default)
                        .autocorrectionDisabled().onSubmit { if valid { send(false) } }
                    HStack {
                        if value(5) == 0 { Button("Cancel") { send(true) } }
                        Spacer()
                        Text("\(text.utf16.count)/\(limit)").foregroundColor(valid ? .secondary : .red)
                        Button(value(8) == 1 ? "Confirm" : "OK") { send(false) }.buttonStyle(.borderedProminent).disabled(!valid)
                    }
                }.padding().background(.regularMaterial,in:RoundedRectangle(cornerRadius:18)).padding()
            }.frame(maxWidth:480)
        }.onAppear { text = string(0); editing = true }
    }
}


// Same string values as the LiveArea settings stored in the host app.
private struct SwitchOptionRow: View {
    let title: String
    let key: String
    @Binding var values: [String: String]
    var body: some View {
        Picker(title, selection: Binding(get: { values[key] ?? "" }, set: { value in
            values[key] = value.isEmpty ? nil : value
        })) {
            Text("Default").tag("")
            if key == "eden_resolution" {
                ForEach(["0.25x", "0.5x", "0.75x", "1x", "1.25x", "1.5x", "2x"], id: \.self) { Text($0).tag($0) }
            } else if key == "eden_filter" {
                Text("Bilinear").tag("linear")
                Text("AMD FSR").tag("fsr")
                Text("Nearest").tag("nearest")
            } else if key == "eden_output" {
                Text("Native").tag("0")
                ForEach([720, 900, 1080], id: \.self) { Text("\($0)p").tag(String($0)) }
            } else if key == "eden_target" {
                Text("Automatic").tag("0")
                Text("60 FPS").tag("60")
                Text("90 FPS").tag("90")
                Text("120 FPS").tag("120")
            } else {
                Text("On").tag("1")
                Text("Off").tag("0")
            }
        }
    }
}

private struct SwitchProfile: View {
    let key: String
    @State private var values: [String:String]
    init(id: String) {
        let name = "eden.game." + id
        key = name
        _values = State(initialValue: UserDefaults.standard.dictionary(forKey:name) as? [String:String] ?? [:])
    }
    private func option(_ title: String, _ name: String) -> some View {
        SwitchOptionRow(title:title, key:"eden_" + name, values:$values)
    }
    var body: some View {
        Form {
            Section {
                Text("Changes apply the next time you start this game. Default follows your global Switch settings.")
                option("Resolution","resolution")
                option("Output height","output")
                option("Scaling filter","filter")
                option("Docked mode","use_docked")
                if HKHighRequired() { Text("High GPU accuracy is required for this game.") }
                else { option("High GPU accuracy","accurate") }
                option("Disk shader cache","cache")
                option("Asynchronous shaders","async_shaders")
                option("Asynchronous presentation","present")
            }
            Section("Performance") {
                option("MetalFX Spatial","fx")
                option("Frame generation","fg")
                if UIScreen.main.maximumFramesPerSecond >= 90 { option("Frame generation target","target") }
                Text("MetalFX scales the game to the output height. Frame generation draws pictures between the game’s own.")
                option("Frame limiter","speed_limit")
                option("Multicore CPU","multi_core")
                option("Asynchronous GPU","async_gpu")
                Button("Use global settings") { values = [:] }
            }
        }
        .navigationTitle("Game settings")
        .onChange(of: values) { UserDefaults.standard.set($0, forKey:key) }
    }
}
