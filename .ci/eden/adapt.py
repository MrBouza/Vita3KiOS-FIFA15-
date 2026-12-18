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

# The upstream view exists only once .starting is published. Wait for its
# first nonempty layout before the C bridge checks the layer pointer.
session = app / "EmulatorSession.swift"
edit(session, "        let started = game.url.path.withCString", """    }

    func startWhenVisible() async {
        guard phase == .starting, let game = currentGame else { return }
        let surface = EdenMetalLayerView.shared
        for _ in 0..<180 {
            guard !Task.isCancelled, phase == .starting else { return }
            if surface.window != nil && !surface.bounds.isEmpty { break }
            try? await Task.sleep(nanoseconds: 16_000_000)
        }
        guard !Task.isCancelled, phase == .starting else { return }
        guard surface.window != nil && !surface.bounds.isEmpty else {
            phase = .failed("The display did not become ready.")
            releaseScope()
            return
        }
        surface.setNeedsLayout()
        surface.layoutIfNeeded()
        let started = game.url.path.withCString""")
edit(app / "EmulationView.swift", ".statusBarHidden(true)", """.statusBarHidden(true)
        .task { await session.startWhenVisible() }""")
edit(session, "guard phase != .idle else { return }", """guard phase != .idle && phase != .stopping else { return }
        endPolling()""")
edit(content, 'Section("Launch failed") { Text(reason) }', '''Section("Launch failed") {
                        Text(reason)
                        Button("Dismiss") { session.stop() }
                    }''')
edit(bridge, '    if (!g.thread_valid) {\n        return;', '''    if (!g.thread_valid) {
        atomic_store(&g.state, EdenBridgeStateIdle);
        return;''')
edit(bridge, '    const int rc = pthread_create', '''    atomic_store(&g.state, EdenBridgeStateStarting);
    const int rc = pthread_create''')
edit(session, '                phase = .idle\n                releaseScope()', '''                stop()
                return''')
# Join on spontaneous shutdown as well as user stops.
edit(session, '''                return
                endPolling()
                currentGame = nil
                UIApplication.shared.isIdleTimerDisabled = false''', '                return')
edit(content, '    @AppStorage("eden_resolution")', '''    @AppStorage("eden_fx") private var fx = false
    @AppStorage("eden_fg") private var fg = false
    @AppStorage("eden_resolution")''')
edit(content, '                    Toggle("Docked mode"', '''                    Toggle("MetalFX Spatial", isOn: $fx)
                    Toggle("2× frame generation", isOn: $fg)
                    if fx || fg {
                        Text("Experimental 960 × 540 presentation bridge. Extra GPU copies can lower game speed. MetalFX targets 1600 × 900 on supported devices.").font(.caption)
                    }
                    Toggle("Docked mode"''')

# Optional presentation bridge. Leave direct MoltenVK untouched by default.
layer = bridge.parent / "EdenMetalLayerView.m"
(bridge.parent / "Presenter.m").write_text((Path(__file__).parent / "Presenter.m").read_text())
edit(layer, '    const CGSize px = self.physicalPixelSize;', '''    extern void HKLayout(CAMetalLayer *);
    HKLayout(self.metalLayer);
    const CGSize px = self.physicalPixelSize;''')
edit(bridge, '    strlcpy(g.rom_path', '''    extern void HKPrepare(void *);
    HKPrepare(g.layer);
    strlcpy(g.rom_path''')
header = bridge.parent / "Eden-Bridging-Header.h"
header.write_text(header.read_text() + "\nvoid HKClear(void);\n")
edit(session, "                self.releaseScope()", "                HKClear()\n                self.releaseScope()")
vk = Path("src/video_core/renderer_vulkan/renderer_vulkan.cpp")
edit(vk.with_suffix(".h"), "    Frame applet_frame;", """    Frame applet_frame{};
    Frame hk_frame{};
    std::optional<vk::Buffer> hk_download;""")
edit(vk, 'namespace Vulkan {\nnamespace {', '''extern "C" bool HKEnabled();
extern "C" void HKSubmit(const void*);
namespace Vulkan {
namespace {''')
edit(vk, '    RenderScreenshot(framebuffers);', '''    RenderScreenshot(framebuffers);
    if (HKEnabled() && swapchain.GetImageFormat() == VK_FORMAT_B8G8R8A8_UNORM) {
        const auto layout = Layout::DefaultFrameLayout(960, 540);
        if (!hk_download) {
            hk_download.emplace(CreateWrappedBuffer(memory_allocator, 960 * 540 * 4, MemoryUsage::Download));
        }
        scheduler.RequestOutsideRenderPassOperationContext();
        blit_swapchain.DrawToFrame(device, rasterizer, &hk_frame, framebuffers, layout,
                                   1, swapchain.GetImageViewFormat());
        scheduler.RequestOutsideRenderPassOperationContext();
        scheduler.Record([this](vk::CommandBuffer cmdbuf) {
            DownloadColorImage(cmdbuf, *hk_frame.image, **hk_download, VkExtent3D{960, 540, 1});
        });
        scheduler.Finish();
        hk_download->Invalidate();
        HKSubmit(hk_download->Mapped().data());
        gpu.RendererFrameEndNotify();
        rasterizer.TickFrame();
        return;
    }''')
