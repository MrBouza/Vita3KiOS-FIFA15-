// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// JIT away from Wi-Fi. LocalDevVPN's tunnel to this device works on Wi-Fi, or with no network at all, but
// not while cellular data is in use. An app can't switch cellular data itself; a shortcut can. When the
// tunnel doesn't answer and the player turned this on, Hinoki runs the "Madeira JIT" shortcut (the one
// Madeira and BCD use, so one shortcut serves all three): it turns cellular data off if there's no Wi-Fi
// and connects LocalDevVPN. Once JIT is ready it runs again and puts both back.
//
// What the shortcut understands (its input is text):
//   "start" [cellular]                       connect LocalDevVPN, cellular data off if asked; returns the
//                                            name of the VPN that was on before, or nothing
//   "done" [cellular] [vpn-off|vpn-restore]  cellular data on; LocalDevVPN off, or the earlier VPN back
// It answers through vita3k://jit-network/success, /error or /cancel (ios_platform.mm passes those on).

import Darwin
import Network
import SwiftUI
import UIKit

@MainActor
final class JITNetwork: ObservableObject {
    static let shared = JITNetwork()

    nonisolated static let shortcutName = "Madeira JIT"
    static let shortcutLink = URL(string: "https://www.icloud.com/shortcuts/0cd955d14dd240e3aa3fed5fa9248a37")!

    private static let enabledKey = "v3k.jitShortcut"
    private static let pendingKey = "v3k.jitShortcut.pending"

    /// Settings › JIT: run the shortcut when the tunnel doesn't answer
    @Published var enabled = UserDefaults.standard.bool(forKey: JITNetwork.enabledKey) {
        didSet { UserDefaults.standard.set(enabled, forKey: Self.enabledKey) }
    }

    /// The shortcut keeps the earlier VPN with an action iOS 27 added; LiveContainer gets the answer links
    static var supported: Bool {
        !JITEnabler.inLiveContainer && ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 27, minorVersion: 0, patchVersion: 0))
    }

    private var canRun: Bool { enabled && Self.supported }

    /// The shortcut is running, or its changes wait to be put back
    var active: Bool { waiting != nil || watching }

    private enum Outcome {
        case answered(String)
        case failed(String)
        case notOpened
    }

    private let monitor = NWPathMonitor()
    private var path: NWPath?

    private var waiting: ((Outcome) -> Void)?
    private var run = 0
    private var leftForShortcut = false
    private var watching = false
    private var ranByItself = false

    /// The "done" still owed to the player. On disk: if Hinoki is closed in between, the next launch does it
    private var pending: String? {
        get { UserDefaults.standard.string(forKey: Self.pendingKey) }
        set { UserDefaults.standard.set(newValue, forKey: Self.pendingKey) }
    }

    private init() {
        monitor.pathUpdateHandler = { [weak self] path in
            MainActor.assumeIsolated { self?.path = path }
        }
        monitor.start(queue: .main)
        let center = NotificationCenter.default
        center.addObserver(forName: Notification.Name("V3KJITNetworkAnswer"), object: nil, queue: .main) { [weak self] note in
            let url = note.object as? URL
            MainActor.assumeIsolated { self?.take(url) }
        }
        center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.waiting != nil else { return }
                self.leftForShortcut = true
            }
        }
        center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.returned() }
        }
    }

    /// Cellular data carries the traffic and there's no Wi-Fi: where the tunnel can't work
    var cellularOnly: Bool {
        guard let path, path.status == .satisfied else { return false }
        return path.usesInterfaceType(.cellular) && !path.usesInterfaceType(.wifi)
    }

    // MARK: Before and after JIT

    /// Makes the tunnel answer if it can, then calls `proceed` (with what went wrong when the shortcut
    /// failed). Nothing but a quick check happens when the tunnel already works or the shortcut is off.
    /// `automatic`: not asked for by a tap; the shortcut then runs once per launch at most, so a JIT that
    /// keeps failing can't keep switching apps. `builtin`: the built-in JIT follows, not a JIT app.
    func prepare(automatic: Bool, builtin: Bool, proceed: @escaping (String?) -> Void) {
        guard canRun, waiting == nil else {
            proceed(nil)
            return
        }
        LocalTunnel.check(within: 0) { [self] reachable in
            guard !reachable, waiting == nil, !(automatic && ranByItself) else {
                watch(builtin: builtin)
                proceed(nil)
                return
            }
            if automatic { ranByItself = true }
            startWhenPathIsKnown { [self] problem in
                watch(builtin: builtin)
                guard problem == nil else {
                    proceed(problem)
                    return
                }
                // LocalDevVPN says it's connected a few seconds before its tunnel answers
                LocalTunnel.check(within: 15) { reachable in
                    v3k_log_ui("JIT shortcut: the tunnel \(reachable ? "answers" : "doesn't answer after 15 s")")
                    proceed(nil)
                }
            }
        }
    }

    /// At launch: an earlier run was cut off before it put things back
    func restoreLeftover() {
        guard pending != nil, !active else { return }
        v3k_log_ui("JIT shortcut: putting back what an earlier run changed")
        restore()
    }

    /// Right after launch iOS hasn't said yet whether this is Wi-Fi or cellular: give it up to a second
    private func startWhenPathIsKnown(tries: Int = 10, completion: @escaping (String?) -> Void) {
        guard path == nil, tries > 0 else {
            start(completion: completion)
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { [self] in
            startWhenPathIsKnown(tries: tries - 1, completion: completion)
        }
    }

    private func start(completion: @escaping (String?) -> Void) {
        guard waiting == nil else {
            completion(nil)
            return
        }
        // What an unfinished earlier run still owes stays owed
        let earlier = pending?.split(separator: " ").map(String.init) ?? []
        let cellular = cellularOnly
        var owed = ["done"]
        if cellular || earlier.contains("cellular") { owed.append("cellular") }
        let vpnWord = earlier.first { $0.hasPrefix("vpn-") }
        if let vpnWord { owed.append(vpnWord) }
        let tunnelWasUp = LocalTunnel.isUp
        pending = owed.joined(separator: " ")

        runShortcut(cellular ? "start cellular" : "start") { [self] outcome in
            switch outcome {
            case .answered(let earlierVPN):
                if vpnWord == nil && !tunnelWasUp {
                    let hadVPN = !earlierVPN.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    pending = (owed + [hadVPN ? "vpn-restore" : "vpn-off"]).joined(separator: " ")
                }
                completion(nil)
            case .failed(let why):
                // It stopped before touching cellular data (or isn't there at all): nothing to put back
                if cellularOnly && vpnWord == nil { pending = nil }
                completion("The JIT shortcut didn't work: \(why)")
            case .notOpened:
                pending = earlier.isEmpty ? nil : earlier.joined(separator: " ")
                completion("The JIT shortcut didn't work: Shortcuts couldn't be opened")
            }
        }
    }

    /// Puts the network back once JIT no longer needs the tunnel: JIT is ready, or enabling it failed
    private func watch(builtin: Bool) {
        guard pending != nil, !watching else { return }
        watching = true
        let began = Date()
        func look() {
            guard pending != nil else {
                watching = false
                return
            }
            let elapsed = Date().timeIntervalSince(began)
            // the first second: `proceed` hasn't handed over to the built-in JIT yet
            let finished = builtin ? (elapsed > 1 && !BuiltinJIT.shared.busy) : v3k_is_jit_enabled()
            // Opening Shortcuts needs Hinoki in front, and must not cut into a JIT setup
            let possible = UIApplication.shared.applicationState == .active && waiting == nil && !v3k_jit_preparing()
            if possible && (finished || elapsed > 120) {
                watching = false
                restore()
                return
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { look() }
        }
        look()
    }

    private func restore() {
        guard let input = pending, waiting == nil else { return }
        pending = nil
        guard input != "done" else { return }
        runShortcut(input) { [self] outcome in
            switch outcome {
            case .answered:
                break
            case .failed(let why):
                v3k_log_ui("JIT shortcut: couldn't put the network back (\(why))")
                if input.contains("cellular") && !cellularOnly {
                    LibraryHost.model.lastMessage = L("The JIT shortcut couldn't turn Cellular Data back on. Turn it on in Control Center or Settings.")
                }
            case .notOpened:
                // the next launch tries again
                pending = input
            }
        }
    }

    // MARK: Running the shortcut

    private func runShortcut(_ input: String, completion: @escaping (Outcome) -> Void) {
        var link = URLComponents()
        link.scheme = "shortcuts"
        link.host = "x-callback-url"
        link.path = "/run-shortcut"
        link.queryItems = [
            URLQueryItem(name: "name", value: Self.shortcutName),
            URLQueryItem(name: "input", value: "text"),
            URLQueryItem(name: "text", value: input),
            URLQueryItem(name: "x-success", value: "vita3k://jit-network/success"),
            URLQueryItem(name: "x-error", value: "vita3k://jit-network/error"),
            URLQueryItem(name: "x-cancel", value: "vita3k://jit-network/cancel"),
        ]
        guard let url = link.url else {
            completion(.notOpened)
            return
        }
        v3k_log_ui("JIT shortcut: running \"\(input)\"")
        run += 1
        let thisRun = run
        leftForShortcut = false
        waiting = completion
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [self] in
            if run == thisRun { finish(.failed("no answer after a minute")) }
        }
        UIApplication.shared.open(url, options: [:]) { [self] opened in
            if !opened && run == thisRun { finish(.notOpened) }
        }
    }

    private func finish(_ outcome: Outcome) {
        guard let completion = waiting else { return }
        waiting = nil
        switch outcome {
        case .answered: v3k_log_ui("JIT shortcut: done")
        case .failed(let why): v3k_log_ui("JIT shortcut: failed, \(why)")
        case .notOpened: v3k_log_ui("JIT shortcut: Shortcuts couldn't be opened")
        }
        completion(outcome)
    }

    private func take(_ url: URL?) {
        guard let url else { return }
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        switch url.lastPathComponent {
        case "success": finish(.answered(value("result")))
        case "error": finish(.failed(value("errorMessage").isEmpty ? "Shortcuts reported an error" : value("errorMessage")))
        default: finish(.failed("it was cancelled"))
        }
    }

    /// Back in Hinoki without an answer (the shortcut isn't there, or was left): don't wait out the minute
    private func returned() {
        guard waiting != nil, leftForShortcut else { return }
        let thisRun = run
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [self] in
            guard run == thisRun, waiting != nil, UIApplication.shared.applicationState == .active else { return }
            finish(.failed("it didn't finish; is \(Self.shortcutName) in the Shortcuts app?"))
        }
    }
}

/// Quick checks of LocalDevVPN's tunnel. DeviceTunnel (JITEnabler.swift) finds the port JIT needs, which
/// takes seconds when there's nothing to find.
enum LocalTunnel {
    private static let lockdownPort: UInt16 = 62078

    private static func deviceAddress() -> sockaddr_in {
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = lockdownPort.bigEndian
        inet_pton(AF_INET, DeviceTunnel.address, &address.sin_addr)
        return address
    }

    private static func connectSocket(_ descriptor: Int32) -> Int32 {
        var address = deviceAddress()
        return withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(descriptor, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
    }

    /// Traffic to the device's tunnel address would leave from LocalDevVPN's own 10.7.x.x address. Connecting
    /// a UDP socket only picks the route: nothing is sent. Without this, a network or another VPN that
    /// accepts every connection would look like a working tunnel
    static var isUp: Bool {
        let descriptor = socket(AF_INET, SOCK_DGRAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        guard connectSocket(descriptor) == 0 else { return false }
        var local = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let result = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(descriptor, $0, &length) }
        }
        guard result == 0 else { return false }
        let ip = UInt32(bigEndian: local.sin_addr.s_addr)
        return ip >> 16 == 0x0A07 && onTunnelInterface(local.sin_addr.s_addr)
    }

    /// A home network can use 10.7.x.x too: the address has to belong to a VPN interface
    private static func onTunnelInterface(_ address: in_addr_t) -> Bool {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return false }
        defer { freeifaddrs(first) }
        var next = first
        while let entry = next?.pointee {
            next = entry.ifa_next
            guard let raw = entry.ifa_addr, raw.pointee.sa_family == sa_family_t(AF_INET) else { continue }
            let ip = raw.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
            if ip == address && String(cString: entry.ifa_name).hasPrefix("utun") { return true }
        }
        return false
    }

    /// The device answers through the tunnel. Blocks for up to 0.6 s
    private static func answers() -> Bool {
        guard isUp else { return false }
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var on: Int32 = 1
        setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
        if connectSocket(descriptor) == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var wait = pollfd(fd: descriptor, events: Int16(POLLOUT), revents: 0)
        guard poll(&wait, 1, 600) > 0 else { return false }
        var failure: Int32 = 0
        var length = socklen_t(MemoryLayout<Int32>.size)
        return getsockopt(descriptor, SOL_SOCKET, SO_ERROR, &failure, &length) == 0 && failure == 0
    }

    /// Checks until the device answers or `seconds` have passed (at least once)
    static func check(within seconds: TimeInterval, completion: @escaping @MainActor (Bool) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            let deadline = Date().addingTimeInterval(seconds)
            var reachable = answers()
            while !reachable && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.25)
                reachable = answers()
            }
            let result = reachable
            DispatchQueue.main.async { MainActor.assumeIsolated { completion(result) } }
        }
    }
}

/// Settings › JIT: JIT without Wi-Fi
struct JITShortcutSection: View {
    @ObservedObject private var network = JITNetwork.shared

    var body: some View {
        if JITNetwork.supported {
            Section {
                Toggle("Use the JIT shortcut", isOn: $network.enabled)
                Button {
                    UIApplication.shared.open(JITNetwork.shortcutLink)
                } label: {
                    Label("Add the shortcut", systemImage: "plus.square.on.square")
                }
            } header: {
                Text("JIT on cellular data")
            } footer: {
                Text("LocalDevVPN doesn't work over cellular data. With this shortcut, Hinoki turns Cellular Data off when there's no Wi-Fi, connects LocalDevVPN, enables JIT, then puts both back. Add it once and keep its name, Madeira JIT (Madeira and BCD use the same one). Enable JIT once on Wi-Fi first: the Developer Disk Image has to be downloaded.")
            }
        }
    }
}
