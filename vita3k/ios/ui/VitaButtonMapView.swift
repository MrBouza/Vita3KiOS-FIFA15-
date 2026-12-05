// Vita3K emulator project
// Copyright (C) 2026 Vita3K team
// SPDX-License-Identifier: GPL-2.0-or-later

import GameController
import SwiftUI

/// Button mapping on a drawing of a PS Vita: tap a button to see which controller button triggers it and
/// change it (from a list, or by pressing the controller button). Pressing buttons on a connected
/// controller lights up the Vita button they trigger, so the mapping can be tested right here.
struct VitaButtonMapView: View {
    /// Vita buttons by mapping slot (the SDL gamepad button number the slot stands for)
    struct VitaButton: Identifiable, Hashable {
        let id: Int32
        let name: String
        let glyph: String
    }

    static let buttons: [Int32: VitaButton] = [
        0: VitaButton(id: 0, name: "Cross", glyph: "✕"), 1: VitaButton(id: 1, name: "Circle", glyph: "○"),
        2: VitaButton(id: 2, name: "Square", glyph: "□"), 3: VitaButton(id: 3, name: "Triangle", glyph: "△"),
        4: VitaButton(id: 4, name: "Select", glyph: "SELECT"), 5: VitaButton(id: 5, name: "PS button", glyph: "PS"),
        6: VitaButton(id: 6, name: "Start", glyph: "START"), 7: VitaButton(id: 7, name: "L3 (PS TV)", glyph: "L3"),
        8: VitaButton(id: 8, name: "R3 (PS TV)", glyph: "R3"), 9: VitaButton(id: 9, name: "L", glyph: "L"),
        10: VitaButton(id: 10, name: "R", glyph: "R"), 11: VitaButton(id: 11, name: "D-pad up", glyph: "▲"),
        12: VitaButton(id: 12, name: "D-pad down", glyph: "▼"), 13: VitaButton(id: 13, name: "D-pad left", glyph: "◀"),
        14: VitaButton(id: 14, name: "D-pad right", glyph: "▶"),
    ]

    static let physicalNames: [Int32: String] = [
        0: "Bottom face (A / ✕)", 1: "Right face (B / ○)", 2: "Left face (X / □)", 3: "Top face (Y / △)",
        4: "View / Select / Share", 5: "Home / PS", 6: "Menu / Start / Options",
        7: "Left stick press", 8: "Right stick press", 9: "Left shoulder", 10: "Right shoulder",
        11: "D-pad up", 12: "D-pad down", 13: "D-pad left", 14: "D-pad right",
    ]

    /// A game's own mapping (its page) instead of the global one
    var titleId: String? = nil

    static func gameKey(_ titleId: String) -> String { "v3k.binds." + titleId }

    /// Sends a game's own mapping to the core before it starts (or the global one when it has none)
    static func applyGameBinds(_ titleId: String) {
        if let own = UserDefaults.standard.array(forKey: gameKey(titleId)) as? [Int], own.count >= 15 {
            var binds = own.prefix(15).map { Int16($0) }
            binds.withUnsafeMutableBufferPointer { v3k_set_game_controller_binds($0.baseAddress) }
        } else {
            v3k_set_game_controller_binds(nil)
        }
    }

    @State private var binds: [Int32] = Array(0..<15)
    @State private var selected: Int32? = 0
    @State private var side = 0 // 0 front, 1 back
    @State private var listening = false
    @StateObject private var pad = PadWatcher()

    /// Vita buttons lit by what's held on the controller right now (through the mapping)
    private var lit: Set<Int32> {
        var out = Set<Int32>()
        for physical in pad.held {
            for (slot, bound) in binds.enumerated() where bound == physical { out.insert(Int32(slot)) }
        }
        return out
    }

    var body: some View {
        Form {
            Section {
                Picker("Side", selection: $side) {
                    Text("Front").tag(0)
                    Text("Back").tag(1)
                }
                .pickerStyle(.segmented)
                .listRowBackground(Color.clear)
                VitaDrawing(side: side, selected: selected, lit: lit) { slot in
                    selected = slot
                    listening = false
                }
                .aspectRatio(182.0 / 95.0, contentMode: .fit)
                .listRowInsets(EdgeInsets(top: 8, leading: 4, bottom: 8, trailing: 4))
                .listRowBackground(Color.clear)
            } footer: {
                Text(pad.connected ? "Press buttons on \(pad.name): the PS Vita button each one triggers lights up." : "Connect a controller to test the mapping here. Tap a button on the PS Vita to change it.")
            }

            if let slot = selected, let button = Self.buttons[slot] {
                Section {
                    LabeledContent("PS Vita button", value: "\(button.glyph == button.name ? "" : button.glyph + "  ")\(button.name)")
                    Picker("Controller button", selection: Binding(
                        get: { binds[Int(slot)] },
                        set: { assign(slot, $0) })) {
                        ForEach(0..<15, id: \.self) { physical in
                            Text(Self.physicalNames[Int32(physical)] ?? "Button \(physical)").tag(Int32(physical))
                        }
                    }
                    if pad.connected {
                        Button {
                            pad.lastPressed = nil
                            listening.toggle()
                        } label: {
                            Label(listening ? "Press a controller button…" : "Assign by pressing a button", systemImage: listening ? "dot.radiowaves.left.and.right" : "hand.tap")
                        }
                    }
                } header: {
                    Text("Selected")
                }
            }

            Section {
                Button("Swap ✕ and ○ (Japanese style)") {
                    let cross = binds[0]
                    assign(0, binds[1])
                    assign(1, cross)
                }
                Button(titleId == nil ? L("Reset to default") : L("Use the global mapping"), role: .destructive) {
                    if let titleId {
                        UserDefaults.standard.removeObject(forKey: Self.gameKey(titleId))
                    } else {
                        v3k_reset_controller_binds()
                    }
                    load()
                }
                NavigationLink("List view") { ControllerMappingView() }
            } footer: {
                Text("Applies to physical controllers; the on-screen buttons follow it automatically. The touch screen and rear touchpad work by touch (rear touch has its own on-screen buttons in games).")
            }
        }
        .navigationTitle(titleId == nil ? L("Button mapping") : L("Button mapping for this game"))
        .onAppear {
            load()
            pad.start()
        }
        .onDisappear { pad.stop() }
        .onValueChange(of: pad.lastPressed) { _, pressed in
            guard listening, let pressed, let slot = selected else { return }
            assign(slot, pressed)
            listening = false
            // cleared so the same button can be assigned again to another slot right after
            pad.lastPressed = nil
        }
    }

    private func assign(_ slot: Int32, _ physical: Int32) {
        binds[Int(slot)] = physical
        if let titleId {
            UserDefaults.standard.set(binds.map { Int($0) }, forKey: Self.gameKey(titleId))
        } else {
            _ = v3k_set_controller_bind(slot, physical)
        }
    }

    private func load() {
        if let titleId, let own = UserDefaults.standard.array(forKey: Self.gameKey(titleId)) as? [Int], own.count >= 15 {
            binds = own.prefix(15).map { Int32($0) }
            return
        }
        guard let pointer = v3k_controller_binds_json() else { return }
        let json = String(cString: pointer)
        v3k_free_string(pointer)
        if let data = json.data(using: .utf8), let decoded = try? JSONDecoder().decode([Int32].self, from: data), decoded.count >= 15 {
            binds = decoded
        }
    }
}

/// Watches the current controller and reports held buttons as SDL gamepad button numbers
final class PadWatcher: ObservableObject {
    @Published var held = Set<Int32>()
    @Published var lastPressed: Int32?
    @Published var connected = false
    @Published var name = "your controller"
    private var observers: [NSObjectProtocol] = []

    func start() {
        attach()
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: .main) { [weak self] _ in self?.attach() })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: .main) { [weak self] _ in self?.attach() })
    }

    func stop() {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        GCController.controllers().forEach { $0.extendedGamepad?.valueChangedHandler = nil }
    }

    private func attach() {
        guard let controller = GCController.current ?? GCController.controllers().first, let gamepad = controller.extendedGamepad else {
            connected = false
            held = []
            return
        }
        connected = true
        name = controller.vendorName ?? "your controller"
        gamepad.valueChangedHandler = { [weak self] gp, _ in
            var now = Set<Int32>()
            let pairs: [(GCControllerButtonInput?, Int32)] = [
                (gp.buttonA, 0), (gp.buttonB, 1), (gp.buttonX, 2), (gp.buttonY, 3),
                (gp.buttonOptions, 4), (gp.buttonHome, 5), (gp.buttonMenu, 6),
                (gp.leftThumbstickButton, 7), (gp.rightThumbstickButton, 8),
                (gp.leftShoulder, 9), (gp.rightShoulder, 10),
                (gp.dpad.up, 11), (gp.dpad.down, 12), (gp.dpad.left, 13), (gp.dpad.right, 14),
            ]
            for (input, id) in pairs where input?.isPressed == true { now.insert(id) }
            DispatchQueue.main.async {
                guard let self else { return }
                let fresh = now.subtracting(self.held)
                self.held = now
                if let first = fresh.sorted().first { self.lastPressed = first }
            }
        }
    }
}

/// A PS Vita (PCH-1000) as a clean line drawing, to scale from its real measurements: 182 x 83.5 mm,
/// 5" screen, controls where they sit on the real system. Everything is placed in millimetres and scaled
/// to fit; the lines take the text colour, so it reads in light and dark. Front or back; every mappable
/// button is tappable, the selected one is outlined in the accent colour and a held one is filled with it.
struct VitaDrawing: View {
    let side: Int
    let selected: Int32?
    let lit: Set<Int32>
    let tap: (Int32) -> Void

    static let bodyW: CGFloat = 182
    static let bodyH: CGFloat = 83.5

    /// Line colour of the drawing
    private var ink: Color { Color.primary.opacity(0.82) }

    /// The body: straight top and bottom edges, rounded ends (elliptical corners)
    static func bodyPath(in rect: CGRect) -> Path {
        let rx = rect.width * (38 / bodyW), ry = rect.height * (40.5 / bodyH)
        var path = Path()
        let r = rect
        path.move(to: CGPoint(x: r.minX + rx, y: r.minY))
        path.addLine(to: CGPoint(x: r.maxX - rx, y: r.minY))
        path.addCurve(to: CGPoint(x: r.maxX, y: r.midY), control1: CGPoint(x: r.maxX - rx * 0.45, y: r.minY), control2: CGPoint(x: r.maxX, y: r.midY - ry * 0.55))
        path.addCurve(to: CGPoint(x: r.maxX - rx, y: r.maxY), control1: CGPoint(x: r.maxX, y: r.midY + ry * 0.55), control2: CGPoint(x: r.maxX - rx * 0.45, y: r.maxY))
        path.addLine(to: CGPoint(x: r.minX + rx, y: r.maxY))
        path.addCurve(to: CGPoint(x: r.minX, y: r.midY), control1: CGPoint(x: r.minX + rx * 0.45, y: r.maxY), control2: CGPoint(x: r.minX, y: r.midY + ry * 0.55))
        path.addCurve(to: CGPoint(x: r.minX + rx, y: r.minY), control1: CGPoint(x: r.minX, y: r.midY - ry * 0.55), control2: CGPoint(x: r.minX + rx * 0.45, y: r.minY))
        path.closeSubpath()
        return path
    }

    var body: some View {
        GeometryReader { geo in
            // millimetres -> points, the body centred and as large as fits (room above for L/R)
            let k = min(geo.size.width / (Self.bodyW + 4), geo.size.height / (Self.bodyH + 8))
            let ox = (geo.size.width - Self.bodyW * k) / 2, oy = (geo.size.height - Self.bodyH * k) / 2 + 2 * k
            let mm = { (x: CGFloat, y: CGFloat) in CGPoint(x: ox + x * k, y: oy + y * k) }
            let bodyRect = CGRect(x: ox, y: oy, width: Self.bodyW * k, height: Self.bodyH * k)
            let line = max(1, 0.4 * k)
            ZStack {
                // shoulder buttons (top edge, at the corners; swapped on the back)
                shoulder(side == 0 ? 9 : 10, rect: CGRect(x: ox + 9 * k, y: oy - 2.4 * k, width: 34 * k, height: 5 * k), k: k)
                shoulder(side == 0 ? 10 : 9, rect: CGRect(x: ox + (Self.bodyW - 43) * k, y: oy - 2.4 * k, width: 34 * k, height: 5 * k), k: k)
                // shell: the outline, filled with the background so the shoulders sit behind it
                Self.bodyPath(in: bodyRect).fill(Color(uiColor: .systemBackground))
                Self.bodyPath(in: bodyRect).stroke(ink, lineWidth: line * 1.3)
                if side == 0 { front(mm: mm, k: k, body: bodyRect, line: line) } else { back(mm: mm, k: k, body: bodyRect, line: line) }
            }
        }
    }

    // MARK: front

    @ViewBuilder private func front(mm: @escaping (CGFloat, CGFloat) -> CGPoint, k: CGFloat, body: CGRect, line: CGFloat) -> some View {
        // the front panel's edge, a little inside the outline
        Self.bodyPath(in: body.insetBy(dx: 2.2 * k, dy: 2.2 * k)).stroke(ink.opacity(0.55), lineWidth: line * 0.8)
        // 5" screen, 110.7 x 62.7 mm, centred
        Rectangle()
            .stroke(ink, lineWidth: line * 1.2)
            .overlay(Text("Touch screen").font(.system(size: 4 * k, weight: .medium)).foregroundStyle(.secondary))
            .frame(width: 110.7 * k, height: 62.7 * k)
            .position(mm(91, 41.75))
        // front camera, above the face buttons
        Circle().stroke(ink, lineWidth: line).frame(width: 3.4 * k, height: 3.4 * k).position(mm(149, 14.5))
        // D-pad: four separate keys around (21.5, 29)
        dpadKey(11, at: mm(21.5, 29 - 6.4), k: k, line: line, rotation: 0)
        dpadKey(12, at: mm(21.5, 29 + 6.4), k: k, line: line, rotation: 180)
        dpadKey(13, at: mm(21.5 - 6.4, 29), k: k, line: line, rotation: 270)
        dpadKey(14, at: mm(21.5 + 6.4, 29), k: k, line: line, rotation: 90)
        // face buttons around (160.5, 29)
        face(3, at: mm(160.5, 29 - 8.6), k: k, line: line)
        face(0, at: mm(160.5, 29 + 8.6), k: k, line: line)
        face(2, at: mm(160.5 - 8.6, 29), k: k, line: line)
        face(1, at: mm(160.5 + 8.6, 29), k: k, line: line)
        // analogue sticks in their wells (pressable on a PS TV: L3/R3)
        stick(7, at: mm(27, 55.5), k: k, line: line)
        stick(8, at: mm(155, 55.5), k: k, line: line)
        // speaker grilles beside the sticks
        speaker(at: mm(10.5, 55.5), k: k)
        speaker(at: mm(171.5, 55.5), k: k)
        // PS button bottom left; Select and Start bottom right
        oval(5, at: mm(21, 72.5), size: CGSize(width: 9 * k, height: 5.4 * k), k: k, line: line, text: "PS")
        oval(4, at: mm(150.5, 72.5), size: CGSize(width: 8.4 * k, height: 4.4 * k), k: k, line: line, text: "SELECT")
        oval(6, at: mm(161.5, 72.5), size: CGSize(width: 8.4 * k, height: 4.4 * k), k: k, line: line, text: "START")
    }

    // MARK: back

    @ViewBuilder private func back(mm: @escaping (CGFloat, CGFloat) -> CGPoint, k: CGFloat, body: CGRect, line: CGFloat) -> some View {
        Self.bodyPath(in: body.insetBy(dx: 2.2 * k, dy: 2.2 * k)).stroke(ink.opacity(0.55), lineWidth: line * 0.8)
        // finger grips
        Ellipse().stroke(ink.opacity(0.7), lineWidth: line).frame(width: 24 * k, height: 46 * k).position(mm(24, 46))
        Ellipse().stroke(ink.opacity(0.7), lineWidth: line).frame(width: 24 * k, height: 46 * k).position(mm(158, 46))
        // rear touchpad
        RoundedRectangle(cornerRadius: 3 * k)
            .stroke(ink, lineWidth: line * 1.2)
            .overlay(VStack(spacing: 1.5 * k) {
                Text("Rear touchpad").font(.system(size: 4.2 * k, weight: .semibold)).foregroundStyle(.primary)
                Text("Works by touch: games show on-screen rear-touch buttons").font(.system(size: 2.8 * k)).foregroundStyle(.secondary)
            })
            .frame(width: 98 * k, height: 50 * k)
            .position(mm(91, 46))
        // rear camera
        Circle().stroke(ink, lineWidth: line).frame(width: 4 * k, height: 4 * k).position(mm(91, 11))
    }

    // MARK: pieces

    /// fill (held), outline colour and width factor (selected)
    private func look(_ id: Int32) -> (fill: Color, stroke: Color, width: CGFloat) {
        if lit.contains(id) { return (Color.accentColor, Color.accentColor, 1.6) }
        if selected == id { return (Color.accentColor.opacity(0.18), Color.accentColor, 1.8) }
        return (Color(uiColor: .systemBackground), ink, 1)
    }

    private func dpadKey(_ id: Int32, at p: CGPoint, k: CGFloat, line: CGFloat, rotation: Double) -> some View {
        let c = look(id)
        // one key: rounded outer end, pointed toward the centre
        let key = CornerRoundedRectangle(topLeadingRadius: 1.4 * k, bottomLeadingRadius: 0.6 * k, bottomTrailingRadius: 0.6 * k, topTrailingRadius: 1.4 * k)
        return key.fill(c.fill).overlay(key.stroke(c.stroke, lineWidth: line * c.width))
            .overlay(Triangle().stroke(lit.contains(id) ? Color.white : ink, lineWidth: line * 0.8)
                .frame(width: 2.6 * k, height: 2 * k).offset(y: -0.4 * k))
            .frame(width: 6.2 * k, height: 6.2 * k)
            .rotationEffect(.degrees(rotation))
            .position(p)
            .contentShape(Rectangle()).onTapGesture { tap(id) }
            .accessibilityLabel(VitaButtonMapView.buttons[id]?.name ?? "")
    }

    private func face(_ id: Int32, at p: CGPoint, k: CGFloat, line: CGFloat) -> some View {
        let c = look(id)
        let mark = lit.contains(id) ? Color.white : ink
        return Circle().fill(c.fill)
            .overlay(Circle().stroke(c.stroke, lineWidth: line * c.width))
            .overlay(FaceSymbol(id: id).stroke(mark, style: StrokeStyle(lineWidth: line * 0.9, lineCap: .round, lineJoin: .round))
                .frame(width: 3.6 * k, height: 3.6 * k))
            .frame(width: 7.4 * k, height: 7.4 * k)
            .position(p)
            .contentShape(Circle()).onTapGesture { tap(id) }
            .accessibilityLabel(VitaButtonMapView.buttons[id]?.name ?? "")
    }

    private func stick(_ id: Int32, at p: CGPoint, k: CGFloat, line: CGFloat) -> some View {
        let c = look(id)
        return ZStack {
            // the well around it
            RoundedRectangle(cornerRadius: 7.5 * k, style: .continuous).stroke(ink.opacity(0.6), lineWidth: line * 0.8)
                .frame(width: 15.5 * k, height: 16.5 * k)
            Circle().fill(c.fill).overlay(Circle().stroke(c.stroke, lineWidth: line * c.width))
                .frame(width: 11.5 * k, height: 11.5 * k)
            Circle().stroke(lit.contains(id) ? Color.white : ink.opacity(0.7), lineWidth: line * 0.8)
                .frame(width: 7.6 * k, height: 7.6 * k)
            Text(VitaButtonMapView.buttons[id]?.glyph ?? "").font(.system(size: 2.6 * k, weight: .bold))
                .foregroundStyle(lit.contains(id) ? Color.white : Color.secondary)
        }
        .position(p)
        .contentShape(Circle()).onTapGesture { tap(id) }
        .accessibilityLabel(VitaButtonMapView.buttons[id]?.name ?? "")
    }

    /// Two columns of three dots
    private func speaker(at p: CGPoint, k: CGFloat) -> some View {
        VStack(spacing: 1.1 * k) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 1.1 * k) {
                    Circle().fill(ink).frame(width: 1.1 * k, height: 1.1 * k)
                    Circle().fill(ink).frame(width: 1.1 * k, height: 1.1 * k)
                }
            }
        }
        .position(p)
        .accessibilityHidden(true)
    }

    private func oval(_ id: Int32, at p: CGPoint, size: CGSize, k: CGFloat, line: CGFloat, text: String) -> some View {
        let c = look(id)
        return Capsule().fill(c.fill).overlay(Capsule().stroke(c.stroke, lineWidth: line * c.width))
            .overlay(Text(text).font(.system(size: (text == "PS" ? 2.6 : 1.5) * k, weight: .bold))
                .foregroundStyle(lit.contains(id) ? Color.white : ink).fixedSize())
            .frame(width: size.width, height: size.height)
            .position(p)
            .contentShape(Rectangle()).onTapGesture { tap(id) }
            .accessibilityLabel(VitaButtonMapView.buttons[id]?.name ?? "")
    }

    private func shoulder(_ id: Int32, rect: CGRect, k: CGFloat) -> some View {
        let c = look(id)
        let line = max(1, 0.4 * k)
        let shape = CornerRoundedRectangle(topLeadingRadius: 2.5 * k, bottomLeadingRadius: 0.5 * k, bottomTrailingRadius: 0.5 * k, topTrailingRadius: 2.5 * k)
        return shape.fill(c.fill).overlay(shape.stroke(c.stroke, lineWidth: line * c.width))
            .overlay(Text(VitaButtonMapView.buttons[id]?.glyph ?? "").font(.system(size: 3 * k, weight: .bold))
                .foregroundStyle(lit.contains(id) ? Color.white : ink).offset(y: -0.9 * k))
            .frame(width: rect.width, height: rect.height)
            .position(x: rect.midX, y: rect.midY)
            .contentShape(Rectangle()).onTapGesture { tap(id) }
            .accessibilityLabel(VitaButtonMapView.buttons[id]?.name ?? "")
    }
}

/// A small triangle pointing up (the D-pad keys' marks)
private struct Triangle: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.midX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.closeSubpath()
        return path
    }
}

/// The face buttons' marks drawn as lines: triangle, circle, cross, square
private struct FaceSymbol: Shape {
    let id: Int32

    func path(in rect: CGRect) -> Path {
        var path = Path()
        switch id {
        case 3: // triangle
            path.move(to: CGPoint(x: rect.midX, y: rect.minY + rect.height * 0.05))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - rect.height * 0.1))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - rect.height * 0.1))
            path.closeSubpath()
        case 1: // circle
            path.addEllipse(in: rect.insetBy(dx: rect.width * 0.05, dy: rect.height * 0.05))
        case 0: // cross
            let r = rect.insetBy(dx: rect.width * 0.08, dy: rect.height * 0.08)
            path.move(to: CGPoint(x: r.minX, y: r.minY))
            path.addLine(to: CGPoint(x: r.maxX, y: r.maxY))
            path.move(to: CGPoint(x: r.maxX, y: r.minY))
            path.addLine(to: CGPoint(x: r.minX, y: r.maxY))
        default: // square
            path.addRect(rect.insetBy(dx: rect.width * 0.1, dy: rect.height * 0.1))
        }
        return path
    }
}
