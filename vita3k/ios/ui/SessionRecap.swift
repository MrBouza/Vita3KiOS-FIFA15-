// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import SwiftUI
import UIKit

/// Session Recap: how a play session went, shown as a card when you come back to the library and kept
/// with the game (its details show the last one). How long you played, the frame rate the game ran at and
/// what reached the screen, hitches, battery used and how warm the phone got. Gathered from the
/// performance overlay's once-a-second sample, which runs whether the overlay is shown or not.
@MainActor
final class SessionRecap {
    static let shared = SessionRecap()

    struct Recap: Codable, Equatable {
        var titleId: String
        var title: String
        var is3DS: Bool
        var ended: Date
        var seconds: Double
        var averageFPS: Double
        var lowFPS: Double
        var averageOutputFPS: Double
        var hitches: Int
        var batteryUsed: Int?
        var peakThermal: Int

        /// e.g. "42 min · 30 FPS (60 on screen) · smooth · 9% battery"
        var summary: String {
            var parts = [Self.duration(seconds)]
            if averageFPS > 0 {
                var fps = String(format: "%.0f FPS", averageFPS)
                if averageOutputFPS > averageFPS + 5 { fps += String(format: L(" (%.0f on screen)"), averageOutputFPS) }
                parts.append(fps)
            }
            parts.append(hitches == 0 ? L("smooth") : hitches == 1 ? L("1 hitch") : String(format: L("%d hitches"), hitches))
            if let batteryUsed, batteryUsed > 0 { parts.append(String(format: L("%d%% battery"), batteryUsed)) }
            if peakThermal >= 2 { parts.append(peakThermal >= 3 ? L("got very hot") : L("got warm")) }
            return parts.joined(separator: " · ")
        }

        static func duration(_ seconds: Double) -> String {
            let minutes = Int((seconds / 60).rounded())
            if minutes < 1 { return L("under a minute") }
            if minutes < 60 { return String(format: L("%d min"), minutes) }
            return String(format: L("%dh %02dm"), minutes / 60, minutes % 60)
        }
    }

    private var titleId: String?
    private var title = ""
    private var is3DS = false
    private var started = Date()
    private var fpsTotal = 0.0
    private var fpsSamples = 0
    private var outputTotal = 0.0
    private var outputSamples = 0
    // the slowest 5-second stretch, so one bad second doesn't name the session
    private var window: [Double] = []
    private var lowFPS = Double.infinity
    private var hitches = 0
    private var batteryStart: Float?
    private var charged = false
    private var peakThermal = 0

    /// Shorter sessions (a quick look, a crash at boot) aren't worth a card
    static let minimumSeconds = 120.0

    func start(titleId: String, title: String, is3DS: Bool) {
        self.titleId = titleId
        self.title = title
        self.is3DS = is3DS
        started = Date()
        fpsTotal = 0
        fpsSamples = 0
        outputTotal = 0
        outputSamples = 0
        window.removeAll(keepingCapacity: true)
        lowFPS = .infinity
        hitches = 0
        UIDevice.current.isBatteryMonitoringEnabled = true
        let device = UIDevice.current
        batteryStart = device.batteryLevel >= 0 ? device.batteryLevel : nil
        charged = device.batteryState == .charging || device.batteryState == .full
        peakThermal = ProcessInfo.processInfo.thermalState.rawValue
    }

    /// Once a second while the game runs (paused games give no frames and are left out)
    func sample(fps: Double, outputFPS: Double, peakGapMs: Double) {
        guard titleId != nil, fps.isFinite, fps > 0 else { return }
        fpsTotal += fps
        fpsSamples += 1
        if outputFPS.isFinite, outputFPS > 0 {
            outputTotal += outputFPS
            outputSamples += 1
        }
        window.append(fps)
        if window.count > 5 { window.removeFirst() }
        if window.count == 5 { lowFPS = min(lowFPS, window.reduce(0, +) / 5) }
        // a picture that stayed on screen for more than a tenth of a second
        if peakGapMs > 100 { hitches += 1 }
        let device = UIDevice.current
        if device.batteryState == .charging || device.batteryState == .full { charged = true }
        peakThermal = max(peakThermal, ProcessInfo.processInfo.thermalState.rawValue)
    }

    /// The session is over: its recap (saved with the game), or nil for a short or empty one
    func finish() -> Recap? {
        guard let titleId else { return nil }
        self.titleId = nil
        let seconds = Date().timeIntervalSince(started)
        guard seconds >= Self.minimumSeconds, fpsSamples >= 30 else { return nil }
        var battery: Int?
        let level = UIDevice.current.batteryLevel
        if let batteryStart, level >= 0, !charged {
            battery = max(0, Int(((batteryStart - level) * 100).rounded()))
        }
        let recap = Recap(titleId: titleId, title: title, is3DS: is3DS, ended: Date(), seconds: seconds,
                          averageFPS: fpsTotal / Double(fpsSamples),
                          lowFPS: lowFPS.isFinite ? lowFPS : fpsTotal / Double(fpsSamples),
                          averageOutputFPS: outputSamples > 0 ? outputTotal / Double(outputSamples) : 0,
                          hitches: hitches, batteryUsed: battery, peakThermal: peakThermal)
        if let data = try? JSONEncoder().encode(recap) {
            UserDefaults.standard.set(data, forKey: Self.key(titleId))
        }
        return recap
    }

    static var enabled: Bool { UserDefaults.standard.object(forKey: "hinoki.sessionRecap") as? Bool ?? true }

    static func key(_ titleId: String) -> String { "hinoki.recap.\(titleId)" }

    /// The last session of a game, if it had one worth keeping
    static func last(for titleId: String) -> Recap? {
        guard let data = UserDefaults.standard.data(forKey: key(titleId)) else { return nil }
        return try? JSONDecoder().decode(Recap.self, from: data)
    }
}

/// The card at the top of the library after a session: the game's name and its recap, gone after a few
/// seconds or with a tap
struct SessionRecapCard: View {
    let recap: SessionRecap.Recap
    let dismiss: () -> Void

    var body: some View {
        VStack {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "flag.checkered")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(Theme.accent)
                    .frame(width: 28)
                VStack(alignment: .leading, spacing: 3) {
                    Text(recap.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(recap.summary)
                        .font(.footnote.monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .frame(maxWidth: 460)
            .background(RoundedRectangle(cornerRadius: 18, style: .continuous).fill(.ultraThinMaterial))
            .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).stroke(Theme.accent.opacity(0.45), lineWidth: 1))
            .shadow(color: .black.opacity(0.3), radius: 12, y: 4)
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .onTapGesture(perform: dismiss)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isButton)
            .accessibilityHint(Text("Dismisses the session recap"))
            Spacer()
        }
    }
}
