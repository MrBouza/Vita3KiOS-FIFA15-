// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI
import UIKit

struct HKPlacement: Codable {
    var x: CGFloat?
    var y: CGFloat?
    var size: CGFloat = 1
    var hidden = false
}

extension PadControlSpec {
    var identity: String {
        switch kind {
        case .button(let id): return "button\(id)"
        case .stick(let id): return "stick\(id)"
        case .dpad: return "dpad"
        }
    }
    var caption: String {
        switch kind {
        case .button(let id): return SwitchBindings.names[Int(id)]
        case .stick(let id): return id == 0 ? "L" : "R"
        case .dpad: return "✛"
        }
    }
}

enum SwitchBindings {
    static let names = ["B","Y","−","+","↑","↓","←","→","A","X","L","R","ZL","ZR","L3","R3"]
    static var prefix = "switch.controls.home"
    static var table = [Int]()
    static var dead: Float = 0.10
    static var flip = false
    static var swap = false
    static var layout: [String:HKPlacement] = [:]
    static var motion = false
    static func configure(_ id: String) {
        prefix = "switch.controls." + id
        let prefs = UserDefaults.standard
        let saved = prefs.array(forKey:prefix + ".keys") as? [Int] ?? []
        table = saved.count == 32 && saved.allSatisfy({ (0...16).contains($0) }) ? saved : (0..<32).map { $0 % 16 }
        dead = min(0.4,max(0,(prefs.object(forKey:prefix + ".dead") as? NSNumber)?.floatValue ?? 0.10))
        flip = prefs.bool(forKey:prefix + ".invert")
        swap = prefs.bool(forKey:prefix + ".swap")
        motion = prefs.bool(forKey:prefix + ".motion")
        layout = (try? JSONDecoder().decode([String:HKPlacement].self,from:prefs.data(forKey:prefix + ".layout") ?? Data())) ?? [:]
    }
    static func map(_ mask: UInt32, hardware: Bool) -> UInt32 {
        guard table.count == 32 else { return mask }
        var result: UInt32 = 0, bits = mask & 65535
        while bits != 0 {
            let target = table[bits.trailingZeroBitCount + (hardware ? 16 : 0)]
            if target < 16 { result |= 1 << target }
            bits &= bits - 1
        }
        return result
    }
}

struct SwitchMapping: View {
    @State private var keys = SwitchBindings.table
    @State private var physical = true
    @State private var dead = SwitchBindings.dead
    @State private var flip = SwitchBindings.flip
    @State private var swap = SwitchBindings.swap
    @State private var motion = SwitchBindings.motion
    var body: some View {
        Form {
            Section {
                Picker("Input",selection:$physical) {
                    Text("Gamepad").tag(true)
                    Text("Touch").tag(false)
                }.pickerStyle(.segmented)
                ForEach(0..<16,id:\.self) { n in
                    Picker(SwitchBindings.names[n],selection:$keys[n + (physical ? 16 : 0)]) {
                        ForEach(0..<16,id:\.self) { i in Text(SwitchBindings.names[i]).tag(i) }
                        Text("Unassigned").tag(16)
                    }
                }
            } header: { Text(HardwareControllerInput.shared.activeControllerName ?? "No controller connected") }
            Section("Analog sticks") {
                Text("Controller dead zone · \(Int((dead*100).rounded()))%")
                Slider(value:$dead,in:0...0.4,step:0.01)
                Toggle("Invert right stick Y",isOn:$flip)
                Toggle("Swap sticks",isOn:$swap)
                Toggle("Controller motion",isOn:$motion)
            }
            Button("Restore defaults") {
                keys = (0..<32).map { $0 % 16 }
                flip = false; swap = false; dead = 0.10; motion = false
            }
        }.navigationTitle("Button mapping").onDisappear {
            let prefs = UserDefaults.standard, key = SwitchBindings.prefix
            prefs.set(keys,forKey:key + ".keys")
            prefs.set(dead,forKey:key + ".dead")
            prefs.set(flip,forKey:key + ".invert")
            prefs.set(swap,forKey:key + ".swap")
            prefs.set(motion,forKey:key + ".motion")
            SwitchBindings.configure(String(key.dropFirst("switch.controls.".count)))
            HardwareControllerInput.shared.updateMotion()
        }
    }
}

struct SwitchLayoutEditor: View {
    @Environment(\.dismiss) private var dismiss
    @State private var draft = SwitchBindings.layout
    @State private var selected = ""
    @State private var dragStart: CGPoint?
    @State private var dock: Int = 0
    @State private var snap = false
    var body: some View {
        GeometryReader { geo in
            let wide = geo.size.width > geo.size.height
            let items = PadLayout.place(specs: PadLayout.specs(landscape:wide),
                in:CGRect(origin:.zero,size:geo.size),safeArea:.zero,userScale:TouchControlSettings.shared.scale,
                placements:draft, editing:true)
            ZStack {
                Color(red:0.05,green:0.07,blue:0.12)
                ForEach(items.indices,id:\.self) { i in
                    tile(items[i],geo.size,wide)
                }
                VStack(spacing:6) {
                    HStack {
                        Button { dock = (dock + 1) % 3 } label: {
                            Image(systemName:"arrow.up.and.down")
                        }.accessibilityLabel("Move editor toolbar")
                        Button("Cancel") { dismiss() }
                        Button("Reset") { draft = [:]; selected = "" }
                        Button(snap ? "Grid ✓" : "Grid") { snap.toggle() }
                        Button("Save") {
                            SwitchBindings.layout = draft
                            UserDefaults.standard.set(try? JSONEncoder().encode(draft),forKey:SwitchBindings.prefix + ".layout")
                            dismiss()
                        }.bold()
                    }
                    if !selected.isEmpty {
                        HStack {
                            Slider(value:Binding(get:{ draft[selected]?.size ?? 1 },set:{ draft[selected,default:HKPlacement()].size = $0 }),in:0.55...1.8)
                            Button(draft[selected]?.hidden == true ? "Show" : "Hide") { draft[selected,default:HKPlacement()].hidden.toggle() }
                        }
                    } else { Text("Drag a control to move it. Tap to resize.").font(.caption) }
                }.padding(10).frame(maxWidth:310).background(.ultraThinMaterial,in:RoundedRectangle(cornerRadius:16))
                    .padding(.vertical,wide ? 12 : 60)
                    .frame(maxHeight:.infinity,alignment:dock == 0 ? .center : (dock == 1 ? .top : .bottom))
            }.onChange(of:wide) { _ in selected = "" }
        }.ignoresSafeArea().preferredColorScheme(.dark).interactiveDismissDisabled()
    }
    private func tile(_ item:PlacedPadControl,_ bounds:CGSize,_ wide:Bool) -> some View {
        let key = (wide ? "w" : "p") + item.spec.identity
        return Text(item.spec.caption).bold()
            .frame(width:max(32,item.frame.width),height:max(32,item.frame.height))
            .background((selected == key ? Color.cyan : Color.indigo).opacity(0.65),in:RoundedRectangle(cornerRadius:16))
            .opacity(draft[key]?.hidden == true ? 0.35 : 1)
            .position(x:item.frame.midX,y:item.frame.midY)
            .gesture(DragGesture(minimumDistance:0,coordinateSpace:.global).onChanged { v in
                selected = key
                let start = dragStart ?? CGPoint(x:item.frame.midX,y:item.frame.midY)
                dragStart = start
                let x = start.x + v.translation.width, y = start.y + v.translation.height
                draft[key,default:HKPlacement()].x = min(1,max(0,(snap ? (x/12).rounded()*12 : x)/max(1,bounds.width)))
                draft[key,default:HKPlacement()].y = min(1,max(0,(snap ? (y/12).rounded()*12 : y)/max(1,bounds.height)))
            }.onEnded { _ in dragStart = nil })
    }
}
