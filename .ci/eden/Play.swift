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
    @State private var seconds = 0
    private let pulse = Timer.publish(every: 0.25, on: .main, in: .common).autoconnect()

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
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: thermal = "Nominal"
        case .fair: thermal = "Fair"
        case .serious: thermal = "Hot"
        case .critical: thermal = "Critical"
        @unknown default: thermal = "—"
        }
    }

    private func toggleMenu() {
        guard session.isRunning, prompt == 0, HKPromptID() == 0 else { return }
        if !menu {
            HKMenuPause(true)
            EdenInputMixer.shared.releaseAll()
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
                    Image(systemName: "ellipsis").font(.headline)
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
            if prompt != 0 {
                SwitchKeyboard(token: prompt) { prompt = 0 }.id(prompt)
            }
        }
        .statusBarHidden(true)
        .task { await session.startWhenVisible() }
        .onAppear {
            monitorWasOn = UIDevice.current.isBatteryMonitoringEnabled
            UIDevice.current.isBatteryMonitoringEnabled = true
            HardwareControllerInput.shared.start()
            sample()
        }
        .onDisappear {
            HardwareControllerInput.shared.stop()
            EdenInputMixer.shared.releaseAll()
            UIDevice.current.isBatteryMonitoringEnabled = monitorWasOn
        }
        .onReceive(NotificationCenter.default.publisher(for: .hkQuick)) { _ in toggleMenu() }
        .onReceive(pulse) { _ in
            guard session.isRunning, !menu else { return }
            let next = HKPromptID()
            if next != prompt {
                EdenInputMixer.shared.releaseAll()
                prompt = next
            }
            seconds &+= 1
            if showRate && seconds % 4 == 0 { sample() }
        }
        .sheet(isPresented: $menu, onDismiss: {
            controlsID &+= 1
            EdenInputMixer.shared.releaseAll()
            if session.isRunning { HKMenuPause(false) }
        }) {
            SwitchQuick(menu: $menu, showRate: $showRate, stats: session.rateDescription + " · " + ram + " · " + thermal + " · " + battery)
                .environmentObject(session).preferredColorScheme(.dark)
        }
    }
}

private struct SwitchQuick: View {
    @EnvironmentObject var session: EmulatorSession
    @Binding var menu: Bool
    @Binding var showRate: Bool
    let stats: String
    @AppStorage("eden_volume") private var volume = 0.8
    @AppStorage("eden.touchControls.enabled") private var touch = true
    @AppStorage("eden.touchControls.hideWithController") private var hide = true
    @AppStorage("eden.touchControls.opacity") private var opacity = 0.55
    @AppStorage("eden.touchControls.scale") private var scale = 0.75
    @AppStorage("eden.touchControls.haptics") private var haptic = true
    @State private var quitting = false
    @State private var edit = false
    private var home: Bool { ["HOME.applet","HOME-clean.applet"].contains(session.currentGame?.url.lastPathComponent ?? "") }
    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button { menu = false } label: { Label("Resume", systemImage: "play.fill") }
                    if home {
                        Button { HKHomeButton(); menu = false } label: { Label("HOME button", systemImage: "house.fill") }
                        NavigationLink("Launch a Hinoki game") { SwitchLaunchList().environmentObject(session) }
                    }
                    Toggle("Performance overlay", isOn: $showRate)
                    HStack {
                        Image(systemName: volume > 0 ? "speaker.wave.2.fill" : "speaker.slash.fill")
                        Slider(value: $volume, in: 0...1, step: 0.05)
                        Text("\(Int((volume * 100).rounded()))%").monospacedDigit()
                    }
                } header: { Text(stats).textCase(nil) }
                Section("Controls") {
                    Button { edit = true } label: { Label("Edit touch layout", systemImage: "hand.draw") }
                    NavigationLink("Controller and button mapping") { SwitchMapping() }
                    Toggle("Touch controls", isOn: $touch)
                    Toggle("Hide with controller", isOn: $hide)
                    Toggle("Haptics", isOn: $haptic)
                    HStack { Text("Size"); Slider(value: $scale, in: 0.6...1.4, step: 0.05) }
                    HStack { Text("Opacity"); Slider(value: $opacity, in: 0.1...1, step: 0.05) }
                }
                Section {
                    Button(role: .destructive) { quitting = true } label: { Label("Stop game",systemImage:"stop.fill") }
                } footer: { Text("Press + and − together on a controller to pause or resume. Volume and controls update on resume.") }
            }
            .navigationTitle(session.currentGame?.name ?? "Paused")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement:.confirmationAction) { Button("Resume") { menu = false } } }
            .confirmationDialog("Stop and lose unsaved progress?",isPresented:$quitting) {
                Button("Stop game",role:.destructive) { session.stop() }
            }
            .fullScreenCover(isPresented:$edit) { SwitchLayoutEditor() }
        }
    }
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
                            if let image = UIImage(contentsOfFile: EdenPaths.dataRoot.appendingPathComponent("icons").appendingPathComponent(game.url.lastPathComponent + ".jpg").path) {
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
