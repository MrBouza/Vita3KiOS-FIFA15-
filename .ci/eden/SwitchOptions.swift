// SPDX-License-Identifier: GPL-3.0-or-later
import SwiftUI

struct SwitchOptions: View {
    @AppStorage("eden_cache") private var cache = true
    @AppStorage("eden_direct") private var direct = true
    @AppStorage("eden_present") private var asyncPresent = true
    @AppStorage("eden_async_shaders") private var asyncShaders = true
    @AppStorage("eden_accurate") private var accurate = false
    @AppStorage("eden.touchControls.scale") private var size = 0.75
    @AppStorage("eden.touchControls.opacity") private var opacity = 0.55
    @AppStorage("eden.touchControls.haptics") private var haptic = true
    @AppStorage("eden.touchControls.hideWithController") private var hide = true
    @AppStorage("eden_volume") private var volume = 0.8

    @AppStorage("eden.directionsOutside") private var outside = true
    @AppStorage("eden.splitDirections") private var split = true
    @AppStorage("eden.showRate") private var rate = false
    @AppStorage("eden.touchControls.enabled") private var touch = true

    @AppStorage("switch.audioBuffer") private var buffer = 60
    @AppStorage("eden_speed_limit") private var limiter = true
    @AppStorage("switch.memory.mode") private var memoryMode = 0
    @AppStorage("v3k.ramHelpers") private var helpers = true
    var body: some View {
        Section("Memory and power") {
            Picker("Memory profile", selection: $memoryMode) {
                Text("Automatic").tag(0)
                Text("Compact").tag(1)
                Text("Standard").tag(2)
            }
            Toggle("Hinoki RAM helpers", isOn: $helpers)
            Text("Separate processes that hold the game's memory, so that iOS doesn't close Hinoki for using too much. As much as they can take is moved to them. The overlay shows the amount mapped. Turning this off also turns it off for Vita.").font(.caption)
            Text("Automatic uses Compact below 7 GB, in Low Power Mode or when hot. Compact limits games to handheld, 0.5× and 720p, keeps the frame limiter on and pauses MetalFX and interpolation. Applies on launch.").font(.caption)
        }
        Section("Processor") {
            Toggle("Fast processor (64-bit games)", isOn: $direct)
            Text("The Switch and this device speak the same language, so games run their own code almost directly. Turn it off only if a game crashes or misbehaves with it. 32-bit games such as Mario Kart 8 Deluxe always use the older way. Applies when a game starts.").font(.caption)
        }
        Section("Rendering") {
            Toggle("Frame limiter", isOn: $limiter)
            Toggle("Disk shader cache", isOn: $cache)
            Toggle("Asynchronous presentation", isOn: $asyncPresent)
            Toggle("Asynchronous shaders", isOn: $asyncShaders)
            Toggle("High GPU accuracy", isOn: $accurate)
            Text("Asynchronous shaders build new effects entirely in the background: they appear a moment late the first time, and the game doesn't stop for them. They are kept for the next session. High GPU accuracy fixes some rendering glitches but is much slower; leave it off unless a game needs it.").font(.caption)
        }
        Section("Switch controls") {
            Toggle("Show touch controls", isOn: $touch)
            Toggle("Separate direction buttons", isOn: $split)
            Toggle("Swap left stick and directions", isOn: $outside)
            Toggle("Show emulation rate", isOn: $rate)
            Text("Control size · \(Int((size * 100).rounded()))%")
            Slider(value: $size, in: 0.6...1.4, step: 0.05)
            Text("Opacity · \(Int((opacity * 100).rounded()))%")
            Slider(value: $opacity, in: 0.1...1.0, step: 0.05)
            Toggle("Button haptics", isOn: $haptic)
            Toggle("Hide touch controls with gamepad", isOn: $hide)
            Button("Reset controls") { size = 0.75; opacity = 0.55; haptic = true; hide = true; outside = true; split = true; touch = true; rate = false }
        }
        Section("Audio") {
            Text("Game volume · \(Int((volume * 100).rounded()))%")
            Slider(value: $volume, in: 0...1, step: 0.05)
            Picker("Audio buffer", selection: $buffer) {
                Text("Low latency (40 ms)").tag(40)
                Text("Balanced (60 ms)").tag(60)
                Text("Extra buffering (100 ms)").tag(100)
            }
            Button("Reset audio") { volume = 0.8; buffer = 60 }
            Text("Changes apply on the next launch. Extra buffering can help with crackling during slow frames.").font(.caption)
        }
    }
}
