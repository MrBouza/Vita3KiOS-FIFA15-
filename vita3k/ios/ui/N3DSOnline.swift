// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

// 3DS online play: a 3DS game's local wireless (local multiplayer, Download Play, trading) over
// Azahar's multiplayer rooms. One player hosts a room, the others join it by its address; the games
// then see each other as if they were next to each other. The same rooms as Azahar and Citra on other
// devices, so a phone can join a room a PC hosts. The core side is hinoki_net.cpp.

import SwiftUI
import UIKit

@MainActor
final class N3DSOnline: ObservableObject {
    static let shared = N3DSOnline()

    struct Member: Decodable, Hashable {
        let name: String
        let game: String
    }

    struct Event: Decodable, Identifiable {
        let id: UInt32
        let kind: String
        let text: String
    }

    private struct Status: Decodable {
        let state: String
        let hosting: Bool
        let room: String
        let slots: Int
        let members: [Member]
        let error: String
        let events: [Event]
    }

    static let defaultPort = 24872

    @Published private(set) var state = "idle"
    @Published private(set) var hosting = false
    @Published private(set) var roomName = ""
    @Published private(set) var slots = 0
    @Published private(set) var members: [Member] = []
    /// Joins, leaves and chat, newest last (at most 40)
    @Published private(set) var log: [Event] = []
    @Published private(set) var busy = false
    @Published var problem: String?

    private var lastEvent: UInt32 = 0
    private var timer: Timer?
    private var watchers = 0

    var inRoom: Bool { state == "joined" || state == "moderator" }

    /// A view showing the room appeared: the status is refreshed every second while one is up
    func startWatching() {
        watchers += 1
        refresh()
        guard timer == nil else { return }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
    }

    func stopWatching() {
        watchers = max(watchers - 1, 0)
        if watchers == 0 {
            timer?.invalidate()
            timer = nil
        }
    }

    func refresh() {
        guard let raw = v3k_n3ds_net_status_json(lastEvent) else { return }
        defer { v3k_free_string(raw) }
        guard let status = try? JSONDecoder().decode(Status.self, from: Data(String(cString: raw).utf8)) else { return }
        let wasInRoom = inRoom
        state = status.state
        hosting = status.hosting
        roomName = status.room
        slots = status.slots
        members = status.members
        if !status.events.isEmpty {
            lastEvent = status.events.map(\.id).max() ?? lastEvent
            // "joined" only says our own join worked: the room's header already shows it
            log.append(contentsOf: status.events.filter { $0.kind != "joined" })
            if log.count > 40 { log.removeFirst(log.count - 40) }
            if let error = status.events.last(where: { $0.kind == "error" }), wasInRoom || !busy {
                problem = Self.message(for: error.text)
            }
        }
    }

    func host(nickname: String, roomName: String, password: String, maxPlayers: Int, port: Int) {
        guard !busy else { return }
        busy = true
        problem = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = v3k_n3ds_net_host(nickname, Int32(port), password, roomName, Int32(maxPlayers))
            let key = result.map { String(cString: $0) }
            if let result { v3k_free_string(result) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finished(key) }
            }
        }
    }

    func join(nickname: String, address: String, port: Int, password: String) {
        guard !busy else { return }
        busy = true
        problem = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let result = v3k_n3ds_net_join(nickname, address, Int32(port), password)
            let key = result.map { String(cString: $0) }
            if let result { v3k_free_string(result) }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finished(key) }
            }
        }
    }

    private func finished(_ key: String?) {
        busy = false
        if let key {
            problem = Self.message(for: key)
            v3k_log_ui("3DS online: \(key)")
        } else {
            log.removeAll()
        }
        refresh()
    }

    func leave() {
        v3k_n3ds_net_leave()
        log.removeAll()
        problem = nil
        refresh()
    }

    func send(_ message: String) {
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        v3k_n3ds_net_chat(text)
    }

    static func message(for key: String) -> String {
        switch key {
        case "network": return L("The network could not start. Check that Hinoki is allowed Local Network access in Settings › Privacy.")
        case "already_in_room": return L("You are already in a room: leave it first.")
        case "create_failed": return L("The room could not be opened. Another app may use that port: try another port.")
        case "could_not_connect": return L("No room answered at that address. Check the address and port, and that the host's room is still open.")
        case "wrong_password": return L("Wrong password.")
        case "name_taken": return L("Somebody in that room already uses this name: pick another.")
        case "console_taken": return L("This phone is already in that room.")
        case "wrong_version": return L("The room runs a different version of the multiplayer protocol (an older or newer Azahar or Citra).")
        case "room_full": return L("The room is full.")
        case "banned": return L("The host has banned you from this room.")
        case "kicked": return L("The host removed you from the room.")
        case "lost_connection": return L("The connection to the room was lost.")
        default: return L("Something went wrong with the room. Try again.")
        }
    }

    /// The room screen over a running game; `closed` runs once it is gone
    static func controller(closed: @escaping () -> Void) -> UIViewController {
        let host = UIHostingController(rootView: N3DSOnlineSheet(done: {}))
        host.rootView = N3DSOnlineSheet { [weak host] in
            host?.dismiss(animated: true, completion: closed)
        }
        host.modalPresentationStyle = .formSheet
        host.overrideUserInterfaceStyle = .dark
        host.isModalInPresentation = true
        return host
    }
}

/// The room screen with a Done button (in a game)
struct N3DSOnlineSheet: View {
    let done: () -> Void

    var body: some View {
        CompatNavigationStack {
            Form { N3DSOnlineSections() }
                .navigationTitle("Online play")
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done", action: done)
                    }
                }
        }
    }
}

/// Settings › Nintendo 3DS › Online play, and the same inside a game
struct N3DSOnlineSections: View {
    @ObservedObject private var online = N3DSOnline.shared
    @AppStorage("n3ds.netNickname") private var nickname = ""
    @AppStorage("n3ds.netAddress") private var address = ""
    @AppStorage("n3ds.netPort") private var port = N3DSOnline.defaultPort
    @AppStorage("n3ds.netRoomName") private var roomName = ""
    @AppStorage("n3ds.netMaxPlayers") private var maxPlayers = 4
    @State private var password = ""
    @State private var hostPassword = ""
    @State private var chat = ""
    @State private var ownAddress = MultiplayerSection.wifiAddress()

    /// The port typed, or the usual one when it isn't a usable port
    private var validPort: Int {
        (1024...65535).contains(port) ? port : N3DSOnline.defaultPort
    }

    private var name: String {
        let trimmed = nickname.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Hinoki" : String(trimmed.prefix(20))
    }

    var body: some View {
        Group {
            if let problem = online.problem {
                Section {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                }
            }
            if online.inRoom {
                roomSections
            } else {
                setupSections
            }
        }
        .onAppear {
            online.startWatching()
            ownAddress = MultiplayerSection.wifiAddress()
        }
        .onDisappear { online.stopWatching() }
    }

    // MARK: In a room

    @ViewBuilder private var roomSections: some View {
        Section {
            LabeledRow("Room", value: online.roomName)
            LabeledRow("Players", value: "\(online.members.count) / \(online.slots)")
            if online.hosting {
                LabeledRow("Your address", value: ownAddress.map { "\($0) : \(validPort)" } ?? L("Not on Wi-Fi"))
            }
        } header: {
            Text(online.hosting ? L("Hosting") : L("Joined"))
        } footer: {
            if online.hosting {
                Text("Others join with your address and port. Keep Hinoki open: the room closes when it goes to the background or you leave.")
            } else {
                Text("Start the game's local wireless mode (local multiplayer, Download Play, trading) on every player's side.")
            }
        }

        Section("Players") {
            ForEach(online.members, id: \.self) { member in
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: member.name)
                    if !member.game.isEmpty {
                        Text(verbatim: member.game).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }

        Section("Chat") {
            ForEach(online.log.suffix(15)) { event in
                Text(verbatim: line(for: event))
                    .font(.callout)
                    .foregroundStyle(event.kind == "chat" ? .primary : .secondary)
            }
            HStack {
                TextField("Message", text: $chat)
                    .submitLabel(.send)
                    .onSubmit(sendChat)
                Button(action: sendChat) { Image(systemName: "paperplane.fill") }
                    .disabled(chat.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }

        Section {
            Button(role: .destructive) { online.leave() } label: {
                Text(online.hosting ? L("Close the room") : L("Leave the room"))
            }
        }
    }

    private func line(for event: N3DSOnline.Event) -> String {
        switch event.kind {
        case "join": return String(format: L("%@ joined"), event.text)
        case "leave": return String(format: L("%@ left"), event.text)
        case "kicked": return String(format: L("%@ was removed"), event.text)
        case "banned": return String(format: L("%@ was banned"), event.text)
        case "error": return N3DSOnline.message(for: event.text)
        default: return event.text
        }
    }

    private func sendChat() {
        online.send(chat)
        chat = ""
    }

    // MARK: Not in a room

    @ViewBuilder private var setupSections: some View {
        Section {
            TextField("Your name in rooms", text: $nickname)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } footer: {
            Text("Play a 3DS game's local wireless mode with players anywhere: local multiplayer, Download Play, trading. One player hosts a room, the others join it. Works with Azahar and Citra on other devices too.")
        }

        Section {
            TextField("Host's address, e.g. 192.168.1.23", text: $address)
                .keyboardType(.URL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            portField
            SecureField("Password (if the room has one)", text: $password)
            Button {
                online.join(nickname: name, address: address.trimmingCharacters(in: .whitespaces), port: validPort, password: password)
            } label: {
                busyLabel("Join")
            }
            .disabled(online.busy || address.trimmingCharacters(in: .whitespaces).isEmpty)
        } header: {
            Text("Join a room")
        }

        Section {
            TextField("Room name", text: $roomName)
            Stepper(value: $maxPlayers, in: 2...16) {
                LabeledRow("Players", value: "\(maxPlayers)")
            }
            SecureField("Password (optional)", text: $hostPassword)
            LabeledRow("This phone", value: ownAddress ?? L("Not on Wi-Fi"))
            Button {
                online.host(nickname: name, roomName: roomName, password: hostPassword, maxPlayers: maxPlayers, port: validPort)
            } label: {
                busyLabel("Host")
            }
            .disabled(online.busy)
        } header: {
            Text("Host a room")
        } footer: {
            Text("On the same Wi-Fi, others join with this phone's address. Over the internet, your router has to forward the port (TCP and UDP) to this phone, and others join with your public address. Allow Local Network access when iOS asks.")
        }
    }

    private var portField: some View {
        HStack {
            Text("Port")
            Spacer()
            TextField("24872", value: $port, format: .number.grouping(.never))
                .keyboardType(.numberPad)
                .multilineTextAlignment(.trailing)
                .frame(maxWidth: 100)
        }
    }

    private func busyLabel(_ title: LocalizedStringKey) -> some View {
        HStack {
            Text(title)
            if online.busy {
                Spacer()
                ProgressView()
            }
        }
    }
}
