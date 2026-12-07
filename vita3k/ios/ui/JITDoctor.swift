// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// JIT doctor: checks everything JIT depends on, in order, and says the one thing to do next.
// Device, iOS version and TXM, whether JIT is on, a debugger attached, the JIT apps found, the
// built-in JIT's pairing file, Local Network access and the LocalDevVPN tunnel. The report can be
// copied for support.

import Metal
import SwiftUI
import UIKit

@MainActor
final class JITDoctorModel: ObservableObject {
    enum State { case pass, fail, info, checking }

    struct Check: Identifiable {
        let id: String
        let title: String
        var detail: String
        var state: State
    }

    @Published private(set) var checks: [Check] = []
    @Published private(set) var advice = ""
    @Published private(set) var action: Action?
    @Published private(set) var running = false

    enum Action { case builtin, provider(JITProvider), importPairing, openSettings }

    private var tunnelOK: Bool?
    private var tunnelProblem: String?

    func run() {
        guard !running else { return }
        running = true
        tunnelOK = nil
        tunnelProblem = nil
        rebuild()
        v3k_log_jit_state("JIT doctor")
        // Only worth probing the tunnel where the built-in JIT could use it
        guard !v3k_is_jit_enabled(), BuiltinJIT.unavailableReason == nil, BuiltinJIT.hasPairingFile else {
            running = false
            rebuild()
            return
        }
        DeviceTunnel.find { [weak self] found in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self else { return }
                    self.tunnelOK = found.port != nil
                    self.tunnelProblem = found.problem
                    self.running = false
                    self.rebuild()
                }
            }
        }
    }

    private func rebuild() {
        var list: [Check] = []
        let device = UIDevice.current
        let chip = MTLCreateSystemDefaultDevice()?.name ?? "unknown GPU"
        list.append(Check(id: "device", title: L("Device"),
                          detail: "\(device.model), iOS \(device.systemVersion), \(chip)\(DeviceTXM.present ? ", TXM" : "")", state: .info))

        let enabled = v3k_is_jit_enabled()
        var status = ""
        if let text = v3k_jit_status_text() {
            status = String(cString: text)
            v3k_free_string(text)
        }
        list.append(Check(id: "jit", title: L("JIT"), detail: enabled ? L("On") : (status.isEmpty ? L("Off") : status), state: enabled ? .pass : .fail))

        if JITEnabler.inLiveContainer {
            list.append(Check(id: "lc", title: "LiveContainer", detail: L("Running inside LiveContainer: enable JIT from LiveContainer or StikDebug. For StikDebug, turn on Use LiveContainer's Bundle ID in LiveContainer's settings."), state: .info))
        }

        let attached = v3k_jit_can_request()
        if !enabled {
            list.append(Check(id: "debugger", title: L("Debugger"),
                              detail: attached ? L("Attached: Hinoki is setting up JIT") : L("Not attached"), state: attached ? .pass : .fail))
        }

        let apps = JITProvider.allCases.filter { $0.isInstalled }
        list.append(Check(id: "apps", title: L("JIT apps found"),
                          detail: apps.isEmpty ? L("None (iOS can hide them; StikDebug may still be installed)") : apps.map(\.rawValue).joined(separator: ", "),
                          state: apps.isEmpty ? .info : .pass))

        if let reason = BuiltinJIT.unavailableReason {
            list.append(Check(id: "builtin", title: L("Built-in JIT"), detail: reason, state: .info))
        } else {
            list.append(Check(id: "pairing", title: L("Pairing file"), detail: BuiltinJIT.hasPairingFile ? L("Imported") : L("None"),
                              state: BuiltinJIT.hasPairingFile ? .pass : .fail))
            if BuiltinJIT.hasPairingFile && !enabled {
                let detail: String
                let state: State
                switch tunnelOK {
                case .none: detail = running ? L("Checking...") : L("Not checked"); state = running ? .checking : .info
                case .some(true): detail = L("Connected"); state = .pass
                case .some(false): detail = tunnelProblem ?? L("Not connected"); state = .fail
                }
                list.append(Check(id: "tunnel", title: "LocalDevVPN", detail: detail, state: state))
            }
        }
        checks = list
        decide(enabled: enabled, attached: attached)
    }

    /// The one next step
    private func decide(enabled: Bool, attached: Bool) {
        action = nil
        if enabled {
            advice = L("JIT is on. Nothing to do.")
            return
        }
        if attached {
            advice = L("The debugger is attached and Hinoki is preparing JIT. Give it a few seconds.")
            return
        }
        if BuiltinJIT.unavailableReason == nil {
            if !BuiltinJIT.hasPairingFile {
                advice = L("Import your pairing file (the one StikDebug uses) and Hinoki will enable JIT by itself every time it opens.")
                action = .importPairing
                return
            }
            if tunnelOK == false {
                if let problem = tunnelProblem, problem.hasPrefix("Local Network") {
                    advice = problem
                    action = .openSettings
                } else {
                    advice = L("Open LocalDevVPN and connect it, then tap Enable JIT.")
                    action = .builtin
                }
                return
            }
            advice = L("Everything is ready: tap Enable JIT.")
            action = .builtin
            return
        }
        if let provider = JITProvider.available.first {
            advice = String(format: L("Enable JIT with %@. Hinoki notices it by itself."), provider.rawValue)
            action = .provider(provider)
        } else {
            advice = L("Enable JIT for Hinoki from the app that installed it (SideStore, AltStore, LiveContainer or TrollStore).")
        }
    }

    var report: String {
        var lines = ["Hinoki JIT doctor"]
        for check in checks {
            let mark: String
            switch check.state {
            case .pass: mark = "OK"
            case .fail: mark = "!!"
            case .info: mark = "--"
            case .checking: mark = ".."
            }
            lines.append("[\(mark)] \(check.title): \(check.detail)")
        }
        lines.append("Next: \(advice)")
        return lines.joined(separator: "\n")
    }
}

struct JITDoctorView: View {
    @StateObject private var model = JITDoctorModel()
    @State private var importing = false
    @State private var copied = false

    var body: some View {
        List {
            Section {
                ForEach(model.checks) { check in
                    HStack(alignment: .top, spacing: 12) {
                        icon(check.state)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(check.title).font(.body.weight(.medium))
                            Text(check.detail).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                    .accessibilityElement(children: .combine)
                }
            }
            Section {
                Text(model.advice)
                if let action = model.action {
                    Button {
                        perform(action)
                    } label: {
                        Label(actionTitle(action), systemImage: "bolt.fill")
                    }
                }
            } header: {
                Text(L("Next step"))
            }
            Section {
                Button(model.running ? L("Checking...") : L("Check again")) { model.run() }
                    .disabled(model.running)
                Button(copied ? L("Copied") : L("Copy report for support")) {
                    UIPasteboard.general.string = model.report
                    copied = true
                }
            }
        }
        .navigationTitle(L("JIT doctor"))
        .onAppear { model.run() }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in
            // JIT may come on while this is open (StikDebug, the built-in JIT)
            if !model.running, v3k_is_jit_enabled() != (model.checks.first { $0.id == "jit" }?.state == .pass) { model.run() }
        }
        .fileImporter(isPresented: $importing, allowedContentTypes: [.propertyList, .xml, .data, .item]) { result in
            if case .success(let url) = result {
                BuiltinJIT.shared.importPairingFile(from: url)
                model.run()
            }
        }
    }

    private func icon(_ state: JITDoctorModel.State) -> some View {
        Group {
            switch state {
            case .pass: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
            case .fail: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
            case .info: Image(systemName: "info.circle").foregroundStyle(.secondary)
            case .checking: ProgressView()
            }
        }
        .frame(width: 22)
    }

    private func actionTitle(_ action: JITDoctorModel.Action) -> String {
        switch action {
        case .builtin: L("Enable JIT")
        case .provider(let provider): String(format: L("Enable JIT with %@"), provider.rawValue)
        case .importPairing: L("Import pairing file")
        case .openSettings: L("Open Settings")
        }
    }

    private func perform(_ action: JITDoctorModel.Action) {
        switch action {
        case .builtin: BuiltinJIT.shared.enable()
        case .provider(let provider): JITEnabler.enable(with: provider)
        case .importPairing: importing = true
        case .openSettings:
            if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        }
    }
}
