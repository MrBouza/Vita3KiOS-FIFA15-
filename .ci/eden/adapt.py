"""Adapt a clean pinned eden-ios dependency for Hinoki. Fail on source drift."""
from pathlib import Path

app = Path("src/ios/App")
bridge = Path("src/ios/Bridge/EdenCoreBridge.m")

def edit(path, before, after):
    src = path.read_text()
    assert src.count(before) == 1, (path, before)
    path.write_text(src.replace(before, after))

root = app / "EdenApp.swift"
edit(root, "@main\nstruct EdenApp: App", """@MainActor
@_cdecl("hinoki_eden_controller")
public func edenController() -> UnsafeMutableRawPointer {
    Unmanaged.passRetained(UIHostingController(rootView: EdenApp())).toOpaque()
}

struct EdenApp: View""")
edit(root, "some Scene {\n        WindowGroup {", "some View {\n        Group {")
edit(root, ".onChange(of: scenePhase)", """.onAppear { eden_bridge_set_visible(true) }
        .onDisappear {
            if session.isRunning || session.phase == .starting { session.stop() }
            UIApplication.shared.isIdleTimerDisabled = false
        }
        .onChange(of: scenePhase)""")
edit(app / "EdenPaths.swift", ".userDomainMask)[0]", '.userDomainMask)[0].appendingPathComponent("Eden", isDirectory: true)')
edit(app / "EdenPaths.swift", " -> Eden", " -> Hinoki -> Eden")
content = app / "ContentView.swift"
edit(content, "                gamesSection", """                if case .failed(let reason) = session.phase {
                    Section("Launch failed") { Text(reason) }
                }
                gamesSection
                Section {
                    Button("HOME Menu") { launchSystem("HOME") }
                    Button("Mii Maker") { launchSystem("Mii") }
                } header: { Text("System software") } footer: {
                    Text("Requires installed firmware and matching keys. Applet support is experimental.")
                }
                Section("Graphics and CPU") {
                    Picker("Resolution", selection: $scale) {
                        ForEach(["0.25x", "0.5x", "0.75x", "1x", "2x"], id: \\.self) { Text($0) }
                    }
                    Toggle("Docked mode", isOn: $docked)
                    Toggle("Multicore CPU", isOn: $multi)
                    Toggle("Asynchronous GPU", isOn: $asyncGPU)
                    Text("MoltenVK • 4 GB guest memory. Changes apply at the next launch. Start at 0.5x to reduce memory use.").font(.caption)
                    Link("Eden iOS source and license", destination: URL(string: "https://github.com/kiddreads/eden-ios/tree/753260d400aeb1e79fc62aed98171343ebef5791")!)
                }""")
edit(content, "    var body: some View {\n        NavigationView", """    @AppStorage("eden_resolution") private var scale = "0.5x"
    @AppStorage("eden_use_docked") private var docked = false
    @AppStorage("eden_multi_core") private var multi = true
    @AppStorage("eden_async_gpu") private var asyncGPU = true

    private func launchSystem(_ name: String) {
        session.start(GameEntry(url: EdenPaths.dataRoot.appendingPathComponent(name + ".applet"),
                                needsSecurityScope: false, sizeBytes: 0))
    }

    var body: some View {
        NavigationView""")
edit(bridge, "static const char *EdenLookupOption(const char *key) {", """static const char *EdenLookupOption(const char *key) {
    if (!key) return NULL;
    @autoreleasepool {
        NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;
        if (!strcmp(key, "eden_resolution")) {
            NSString *s = [prefs stringForKey:@"eden_resolution"];
            if ([s isEqualToString:@"0.25x"]) return "0.25x";
            if ([s isEqualToString:@"0.75x"]) return "0.75x";
            if ([s isEqualToString:@"1x"]) return "1x";
            if ([s isEqualToString:@"2x"]) return "2x";
            return "0.5x";
        }
        if (!strcmp(key, "eden_use_docked") || !strcmp(key, "eden_multi_core") || !strcmp(key, "eden_async_gpu")) {
            NSNumber *setting = [prefs objectForKey:[NSString stringWithUTF8String:key]];
            BOOL value = setting ? setting.boolValue : strcmp(key, "eden_use_docked") != 0;
            return value ? "Enabled" : "Disabled";
        }
    }""")
core = Path("src/libretro_core/retro_core.cpp")
edit(core, '#include "core/core.h"', '''#include "core/core.h"
#include "core/file_sys/content_archive.h"
#include "core/hle/service/am/frontend/applets.h"''')
edit(core, '    const Core::SystemResultStatus result = g_system->Load(*g_emu_window, path, params);', '''    std::string target = path;
    const bool home = path.ends_with("/HOME.applet");
    if (home || path.ends_with("/Mii.applet")) {
        using namespace Service::AM;
        params.program_id = static_cast<u64>(home ? AppletProgramId::QLaunch : AppletProgramId::MiiEdit);
        params.applet_id = home ? AppletId::QLaunch : AppletId::MiiEdit;
        params.applet_type = AppletType::LibraryApplet;
        auto* nand = g_system->GetFileSystemController().GetSystemNANDContents();
        auto nca = nand ? nand->GetEntry(params.program_id, FileSys::ContentRecordType::Program) : nullptr;
        if (!nca || !nca->GetBaseFile()) {
            retro_message msg{"Missing system applet. Check firmware and keys.", 240};
            if (g_environ_cb) g_environ_cb(RETRO_ENVIRONMENT_SET_MESSAGE, &msg);
            return false;
        }
        target = nca->GetBaseFile()->GetFullPath();
        g_system->GetFrontendAppletHolder().SetCurrentAppletId(params.applet_id);
    }
    const Core::SystemResultStatus result = g_system->Load(*g_emu_window, target, params);''')
src = bridge.read_text()
start = src.index("static size_t EdenAudioSampleBatchCB(")
end = src.index("static void EdenAudioSampleCB", start)
bridge.write_text(src[:start] + (Path(__file__).parent / "audio.inc").read_text() + src[end:])
edit(bridge, '    EdenSetStatus("running");', '    OpenOutput();\n    EdenSetStatus("running");')
edit(bridge, '    EdenSetStatus("shutting down");', '    CloseOutput();\n    EdenSetStatus("shutting down");')
edit(bridge, '            window_start = EdenNowSeconds();', '            CloseOutput();\n            OpenOutput();\n            window_start = EdenNowSeconds();')
guide = app / "SetupGuideView.swift"
src = guide.read_text()
guide.write_text(src[:src.index("Audio is silent.")] + "Audio output is experimental.\n\n                    " + src[src.index("There are no save states."):])
