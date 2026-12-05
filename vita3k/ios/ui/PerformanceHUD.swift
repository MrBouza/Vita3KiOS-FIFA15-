// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UIKit

/// What the in-game performance overlay shows, and where (Settings › Performance overlay)
enum HUDSettings {
    struct Item: Identifiable {
        let key: String
        let title: String
        let detail: String
        let defaultOn: Bool
        var id: String { key }
    }

    static let items: [Item] = [
        Item(key: "fps", title: "Frame rate", detail: "Frames per second", defaultOn: true),
        Item(key: "frametime", title: "Frame time", detail: "Milliseconds per frame", defaultOn: false),
        Item(key: "minmax", title: "Min / average / max FPS", detail: "Over the last seconds", defaultOn: false),
        Item(key: "cpu", title: "CPU use", detail: "Share of all CPU cores the emulator uses", defaultOn: false),
        Item(key: "memory", title: "Memory", detail: "Used, and left before iOS would close the app; with RAM helpers on, what they lend", defaultOn: true),
        Item(key: "thermal", title: "Thermal state", detail: "As reported by iOS: Normal, Fair, Serious, Critical", defaultOn: true),
        Item(key: "battery", title: "Battery", detail: "Level and charging", defaultOn: false),
        Item(key: "resolution", title: "Resolution", detail: "Internal rendering resolution", defaultOn: false),
        Item(key: "shaders", title: "New shaders", detail: "Shaders compiled recently (stutter source)", defaultOn: false),
    ]

    static let positions = ["Top left", "Top right", "Bottom left", "Bottom right"]
    static let sizes = ["Small", "Medium", "Large"]

    static var enabled: Bool { UserDefaults.standard.object(forKey: "v3k.hud.enabled") as? Bool ?? false }
    static func isOn(_ key: String) -> Bool {
        UserDefaults.standard.object(forKey: "v3k.hud.\(key)") as? Bool ?? items.first { $0.key == key }?.defaultOn ?? false
    }
    static var position: Int { UserDefaults.standard.object(forKey: "v3k.hud.position") as? Int ?? 0 }
    static var size: Int { UserDefaults.standard.object(forKey: "v3k.hud.size") as? Int ?? 1 }
    static var backgroundOpacity: Double { UserDefaults.standard.object(forKey: "v3k.hud.opacity") as? Double ?? 0.35 }
}

private struct PerfSample: Decodable {
    var fps: Int = 0
    var avgFps: Int = 0
    var minFps: Int = 0
    var maxFps: Int = 0
    var frameMs: Int = 0
    var cpu: Double = 0
    var memoryUsed: UInt64 = 0
    var memoryAvailable: UInt64 = 0
    var resolutionScale: Double = 1
    var width: Int = 960
    var height: Int = 544
    var shadersCompiled: Int = 0
}

/// A small transparent panel above the game. It never takes touches.
final class PerformanceHUDView: UIView {
    private let label = UILabel()
    private var timer: Timer?
    private var helperUse: UInt64 = 0
    private var helperUseCheckedAt = Date.distantPast
    private var batteryStart: (level: Float, time: TimeInterval)?
    // frame generation: in-between frames counted at the last update
    private var presentedCount = v3k_presented_frame_count()
    private var generatedCount = v3k_frame_generation_count()
    private var generatedAt = ProcessInfo.processInfo.systemUptime
    private var unevenCount = v3k_uneven_frame_count()
    private let history = GameHitchHistory()
    let benchmark = GameSceneBenchmark()
    private var recordAfter = 0.0
    let corner = HUDSettings.position

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        backgroundColor = UIColor.black.withAlphaComponent(HUDSettings.backgroundOpacity)
        layer.cornerRadius = 8
        label.numberOfLines = 0
        let size: CGFloat = [10, 12, 15][min(max(HUDSettings.size, 0), 2)]
        label.font = .monospacedDigitSystemFont(ofSize: size, weight: .semibold)
        label.textColor = .white
        label.layer.shadowColor = UIColor.black.cgColor
        label.layer.shadowOpacity = 0.8
        label.layer.shadowRadius = 1.5
        label.layer.shadowOffset = .zero
        addSubview(label)
        isHidden = true
    }

    /// Shown and updating, or hidden and idle (the game menu can turn it on and off mid-game)
    private(set) var active = false

    func setActive(_ active: Bool) {
        self.active = active
        timer?.invalidate()
        timer = nil
        isHidden = !active
        UIDevice.current.isBatteryMonitoringEnabled = HUDSettings.isOn("battery")
        update()
        timer = Timer.scheduledTimer(withTimeInterval: active ? 0.5 : 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.update() }
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    deinit { timer?.invalidate() }

    override func sizeThatFits(_ size: CGSize) -> CGSize {
        let text = label.sizeThatFits(CGSize(width: 320, height: 400))
        return CGSize(width: text.width + 14, height: text.height + 10)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        label.frame = bounds.insetBy(dx: 7, dy: 5)
    }

    func hitchReport(title: String, id: String, close: @escaping () -> Void) -> UIViewController {
        let settings = takeString(v3k_game_settings_json(id)) ?? "{}"
        return history.controller(title: title, id: id, settings: settings, close: close)
    }

    private func update() {
        guard let json = takeString(v3k_perf_json()),
              let data = json.data(using: .utf8),
              let sample = try? JSONDecoder().decode(PerfSample.self, from: data) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let seconds = max(now - generatedAt, 0.001)
        let count = v3k_frame_generation_count()
        let presented = v3k_presented_frame_count()
        let uneven = v3k_uneven_frame_count()
        let outputFPS = Int((Double(presented >= presentedCount ? presented - presentedCount : 0) / seconds).rounded())
        let generatedFPS = Int((Double(count >= generatedCount ? count - generatedCount : 0) / seconds).rounded())
        let irregular = uneven >= unevenCount ? uneven - unevenCount : 0
        let peak = Double(v3k_take_longest_frame_gap_us()) / 1000
        presentedCount = presented
        generatedCount = count
        unevenCount = uneven
        generatedAt = now

        if sample.fps > 0 && now >= recordAfter {
            history.add(json)
            history.add("Output \(outputFPS) FPS, generated \(generatedFPS) FPS, uneven \(irregular), peak present gap \(peak.formatted()) ms")
            benchmark.sample(fps: Double(sample.fps), outputFPS: Double(outputFPS), gap: peak, memory: sample.memoryUsed)
            recordAfter = now + 0.9
        }
        guard active else { return }
        let text = NSMutableAttributedString()
        func line(_ string: String, color: UIColor = .white) {
            if text.length > 0 { text.append(NSAttributedString(string: "\n")) }
            text.append(NSAttributedString(string: string, attributes: [.foregroundColor: color]))
        }
        if HUDSettings.isOn("fps") {
            let color: UIColor = sample.fps >= 28 ? .white : sample.fps >= 20 ? .systemYellow : .systemOrange
            line("\(sample.fps) game FPS", color: color)
            if outputFPS > 0 || v3k_frame_generation_enabled() {
                line("\(outputFPS) presented · \(generatedFPS) generated", color: .systemTeal)
            }
        }
        if HUDSettings.isOn("frametime"), outputFPS > 0 {
            line(String(format: "%.1f ms peak · %llu uneven", peak, irregular), color: irregular == 0 ? .white : .systemYellow)
        }
        if HUDSettings.isOn("frametime") { line("\(sample.frameMs) ms / frame") }
        if HUDSettings.isOn("minmax") { line("\(sample.minFps) / \(sample.avgFps) / \(sample.maxFps)") }
        if HUDSettings.isOn("cpu") {
            let cores = Double(max(ProcessInfo.processInfo.activeProcessorCount, 1))
            line("CPU \(Int((sample.cpu / cores).rounded()))%")
        }
        if HUDSettings.isOn("memory") {
            let used = ByteCountFormatter.string(fromByteCount: Int64(sample.memoryUsed), countStyle: .memory)
            let free = ByteCountFormatter.string(fromByteCount: Int64(sample.memoryAvailable), countStyle: .memory)
            line("RAM \(used) · \(free) left", color: sample.memoryAvailable < 600_000_000 ? .systemOrange : .white)
            // RAM helpers: how much of the game's memory they carry right now (Settings › Memory)
            if v3k_ram_helpers_enabled() {
                let lent = v3k_ram_helpers_backed()
                if lent > 0 {
                    // Counting the touched pages walks the memory map: every 2 seconds is plenty
                    if Date().timeIntervalSince(helperUseCheckedAt) > 2 {
                        helperUse = v3k_ram_helpers_in_use()
                        helperUseCheckedAt = Date()
                    }
                    let lentText = ByteCountFormatter.string(fromByteCount: Int64(lent), countStyle: .memory)
                    let usedText = ByteCountFormatter.string(fromByteCount: Int64(helperUse), countStyle: .memory)
                    let alive = v3k_ram_helpers_live()
                    line("Helpers \(alive) · \(lentText) lent · \(usedText) in use", color: alive > 0 ? .systemGreen : .systemYellow)
                } else {
                    line("Helpers: not lending (see Settings › Memory)", color: .systemOrange)
                }
            }
        }
        if HUDSettings.isOn("thermal") {
            switch ProcessInfo.processInfo.thermalState {
            case .nominal: line("Thermal: Normal")
            case .fair: line("Thermal: Fair", color: .systemYellow)
            case .serious: line("Thermal: Serious", color: .systemOrange)
            case .critical: line("Thermal: Critical", color: .systemRed)
            @unknown default: line("Thermal: ?")
            }
        }
        if HUDSettings.isOn("battery") {
            let device = UIDevice.current
            if device.batteryLevel >= 0 {
                let charging = device.batteryState == .charging || device.batteryState == .full
                let level = device.batteryLevel
                let now = ProcessInfo.processInfo.systemUptime
                // Drain per hour and time left, measured from the moment it was last unplugged (after 3 minutes)
                if charging || batteryStart == nil || level > (batteryStart?.level ?? 0) { batteryStart = charging ? nil : (level, now) }
                var drain = ""
                if let start = batteryStart, now - start.time > 180, start.level - level > 0.005 {
                    let perHour = Double(start.level - level) / ((now - start.time) / 3600)
                    let left = Double(level) / perHour
                    drain = " · −\(Int((perHour * 100).rounded()))%/h · \(Int(left))h\(String(format: "%02d", Int(left * 60) % 60))"
                }
                line("Battery \(Int(level * 100))%\(charging ? " ⚡︎" : "")\(drain)", color: drain.isEmpty || level > 0.2 ? .white : .systemOrange)
            }
        }
        if HUDSettings.isOn("resolution") {
            line("\(sample.width)×\(sample.height) (\(sample.resolutionScale.formatted())×)")
        }
        if HUDSettings.isOn("shaders") && sample.shadersCompiled > 0 {
            line("\(sample.shadersCompiled) new shaders", color: .systemYellow)
        }

        label.attributedText = text
        let wasHidden = isHidden
        isHidden = text.length == 0
        // The controls lay themselves out again only when the overlay's size changed (it used to be the
        // whole overlay, every half second)
        if let controls = superview as? ControlsOverlayView, wasHidden == isHidden {
            controls.hudContentChanged()
        } else {
            superview?.setNeedsLayout()
        }
    }
}


/// A short rolling buffer kept in memory. Sharing always starts from a preview.
@MainActor
final class GameHitchHistory {
    private var entries: [String] = []
    private let start = ProcessInfo.processInfo.systemUptime

    func add(_ sample: String) {
        let elapsed = ProcessInfo.processInfo.systemUptime - start
        entries.append(String(format: "+%.1fs  %@", elapsed, sample))
        if entries.count > 60 { entries.removeFirst() }
    }

    func controller(title: String, id: String, settings: String, close: @escaping () -> Void) -> UIViewController {
        let device = takeString(v3k_perf_device_json()) ?? "{}"
        let report = ([
            "Hinoki hitch report · \(SaveStates.build)",
            "\(title) (\(id))",
            "iOS \(UIDevice.current.systemVersion) · thermal \(ProcessInfo.processInfo.thermalState.rawValue)",
            "Memory \(device)",
            "Settings \(settings)",
        ] + entries).joined(separator: "\n")
        let host = UIHostingController(rootView: HitchReportPreview(report: report, done: {}))
        host.rootView = HitchReportPreview(report: report) { [weak host] in
            host?.dismiss(animated: true, completion: close)
        }
        host.modalPresentationStyle = .overFullScreen
        return host
    }
}

private struct HitchReportPreview: View {
    let report: String
    let done: () -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                Text(report)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding()
            }
            .background(.background)
            .navigationTitle("Hitch report")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done", action: done) }
                ToolbarItem(placement: .primaryAction) { ShareLink(item: report) }
            }
        }
    }
}

/// Controller state and the most recent touch, visible in system screen recordings.
final class GameInputHUD: UILabel {
    static let vitaButtons: [(UInt32, String)] = [
        (0x01, "Select"), (0x02, "L3"), (0x04, "R3"), (0x08, "Start"),
        (0x10, "↑"), (0x20, "→"), (0x40, "↓"), (0x80, "←"),
        (0x100, "L"), (0x200, "R"), (0x400, "L1"), (0x800, "R1"),
        (0x1000, "△"), (0x2000, "○"), (0x4000, "×"), (0x8000, "□"),
    ]
    static let n3dsButtons: [(UInt32, String)] = [
        (1, "A"), (2, "B"), (4, "X"), (8, "Y"), (16, "↑"), (32, "↓"), (64, "←"), (128, "→"),
        (256, "L"), (512, "R"), (1024, "Start"), (2048, "Select"), (4096, "ZL"), (8192, "ZR"),
    ]
    private var lastActivity = 0.0
    var touch: CGPoint?
    var active = false {
        didSet {
            isHidden = !active
            text = active ? L("Inputs") : nil
            touch = nil
        }
    }

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        isHidden = true
        font = .monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        textAlignment = .center
        textColor = .white
        backgroundColor = UIColor.black.withAlphaComponent(0.7)
        layer.cornerRadius = 8
        clipsToBounds = true
        adjustsFontSizeToFitWidth = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    func place(in view: UIView) {
        let width = max(0, min(340, view.bounds.width - 24))
        frame = CGRect(x: (view.bounds.width - width) / 2, y: view.safeAreaInsets.top + 6, width: width, height: 24)
    }

    func update(buttons: UInt32, left: CGPoint, right: CGPoint, names: [(UInt32, String)]) {
        guard active else { return }
        let now = ProcessInfo.processInfo.systemUptime
        var values = names.compactMap { buttons & $0.0 == 0 ? nil : $0.1 }
        for (name, point) in [("L", left), ("R", right)] where hypot(point.x, point.y) > 0.15 {
            values.append("\(name) \(Int(point.x * 100)),\(Int(point.y * 100))")
        }
        if let touch { values.append("Touch \(Int(touch.x)),\(Int(touch.y))") }
        if !values.isEmpty {
            lastActivity = now
            let next = values.joined(separator: "  ·  ")
            if text != next { text = next }
        } else if now - lastActivity > 0.65 {
            let idle = L("Inputs")
            if text != idle { text = idle }
        }
    }

    func updateVita() {
        let packed = v3k_input_overlay_pad()
        let value = v3k_input_overlay_touch()
        touch = value == 0 ? nil : CGPoint(x: Int((value - 1) / 101), y: Int((value - 1) % 101))
        func axis(_ shift: Int) -> CGFloat {
            packed == 0 ? 0 : (CGFloat((packed >> shift) & 255) - 128) / 128
        }
        update(buttons: UInt32(truncatingIfNeeded: packed), left: CGPoint(x: axis(32), y: axis(40)),
               right: CGPoint(x: axis(48), y: axis(56)), names: Self.vitaButtons)
    }
}

@MainActor
final class GameSceneBenchmark {
    private var destination: String?
    private var samples: [Double] = []
    private var outputs: [Double] = []
    private var lastSampleAt = 0.0
    private var largestGap = 0.0
    private var peakMemory: UInt64 = 0
    private var highestThermal = 0
    private var finish: (() -> Void)?

    var isRunning: Bool { destination != nil }

    static func key(titleId: String, is3DS: Bool, profile: GamePerformanceProfile) -> String {
        "hinoki.benchmark.\(is3DS ? "3ds" : "vita").\(titleId).\(profile.rawValue)"
    }

    func start(titleId: String, is3DS: Bool, profile: GamePerformanceProfile, finish: @escaping () -> Void) {
        cancel()
        destination = Self.key(titleId: titleId, is3DS: is3DS, profile: profile)
        highestThermal = ProcessInfo.processInfo.thermalState.rawValue
        self.finish = finish
    }

    func cancel() {
        destination = nil
        samples.removeAll(keepingCapacity: true)
        outputs.removeAll(keepingCapacity: true)
        lastSampleAt = 0
        largestGap = 0
        peakMemory = 0
        finish = nil
    }

    func sample(fps: Double, outputFPS: Double? = nil, gap: Double, memory: UInt64) {
        guard let destination else { return }
        guard UIApplication.shared.applicationState == .active else { cancel(); return }
        let now = ProcessInfo.processInfo.systemUptime
        if lastSampleAt > 0 && now - lastSampleAt > 2.5 { cancel(); return }
        guard fps.isFinite, fps > 0 else { return }
        lastSampleAt = now
        samples.append(fps)
        if let outputFPS, outputFPS > 0 { outputs.append(outputFPS) }
        largestGap = max(largestGap, gap)
        peakMemory = max(peakMemory, memory)
        highestThermal = max(highestThermal, ProcessInfo.processInfo.thermalState.rawValue)
        guard samples.count >= 10 else { return }
        let average = samples.reduce(0, +) / Double(samples.count)
        var report = String(format: "%.1f FPS avg · %.1f FPS low", average, samples.min() ?? 0)
        if !outputs.isEmpty {
            report += String(format: " · %.1f presented", outputs.reduce(0, +) / Double(outputs.count))
        }
        if largestGap > 0 {
            report += String(format: " · %.1f ms peak gap", largestGap)
        }
        if peakMemory > 0 {
            report += " · \(peakMemory / 1_048_576) MiB"
        }
        let thermal = ["Nominal", "Fair", "Serious", "Critical"]
        if thermal.indices.contains(highestThermal) { report += " · \(L(thermal[highestThermal]))" }
        UserDefaults.standard.set(report, forKey: destination)
        let complete = finish
        cancel()
        complete?()
    }
}
