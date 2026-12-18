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

# Host services and memory owned by Hinoki (same ABI as the 3DS host).
base = Path(__file__).parent
for name in ["HinokiHost.h", "HinokiHost.m"]:
    (bridge.parent / name).write_bytes((base / name).read_bytes())
Path(".patch/oaknut/0001-ios-jit-modes.patch").write_bytes((base / "pool.diff").read_bytes())
header.write_text(header.read_text() + """
void HKConfigure(void *, const char *);
NSString * _Nullable HKPendingGame(void);
bool HKPoolMode(void);
bool HKReady(void);
int HKUnpack(const char *, const char *);
""")
edit(root, 'public func edenController() -> UnsafeMutableRawPointer {\n    Unmanaged', '''public func edenController(_ host: UnsafeMutableRawPointer?, _ path: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer {
    HKConfigure(host, path)
    return Unmanaged''')
edit(root, '_ = eden_jit_probe()', 'if !HKPoolMode() { _ = eden_jit_probe() }')
edit(root, '            case .active:', '''            case .active:
                if session.phase == .idle { jit.recheck() }''')
jit = app / 'JITStatus.swift'
edit(jit, '        switch eden_jit_report().verdict {', '''        if HKPoolMode() { return HKReady() ? .viaDebugger : .unavailable }
        switch eden_jit_report().verdict {''')
edit(jit, '        _ = eden_jit_probe()', '        if !HKPoolMode() { _ = eden_jit_probe() }')
edit(jit, 'return "JIT is available for this launch"', 'return HKPoolMode() ? "Hinoki JIT ready" : "JIT ready for this launch"')
edit(jit, 'return "ant.circle"', 'return "cpu.fill"')
edit(jit, 'return .yellow', 'return .green')
edit(jit, '    private static func readDiagnostics() -> String {', '''    private static func readDiagnostics() -> String {
        if HKPoolMode() { return HKReady() ? "Hinoki prepared and tested the shared JIT pool." : "Enable JIT in Hinoki, then check again." }''')
edit(session, '        eden_jit_lock_verdict()', '        if !HKPoolMode() { eden_jit_lock_verdict() }')
dyn = Path('src/dynarmic/src/dynarmic')
space = dyn / 'backend/arm64/address_space.cpp'
src = space.read_text()
assert src.count("mem.ptr(), mem.ptr()") == 3
space.write_text(src.replace('mem.ptr(), mem.ptr()', 'mem.wptr(), mem.ptr()'))
spin = dyn / 'common/spin_lock_arm64.cpp'
src = spin.read_text()
spin.write_text(src[:src.index('namespace {\n\nstruct SpinLockImpl')] + """
void SpinLock::Lock() noexcept {
    while (__atomic_exchange_n(&storage, 1, __ATOMIC_ACQUIRE)) {
        while (__atomic_load_n(&storage, __ATOMIC_RELAXED))
            __asm__ volatile("yield");
    }
}
void SpinLock::Unlock() noexcept {
    __atomic_store_n(&storage, 0, __ATOMIC_RELEASE);
}
} // namespace Dynarmic
""")
for bits in [32, 64]:
    arm = Path(f"src/core/arm/dynarmic/arm_dynarmic_{bits}.cpp")
    s = arm.read_text()
    a = s.index("    config.code_cache_size = std::uint32_t(128_MiB);")
    b = s.index("    config.code_cache_size = std::uint32_t(8_MiB);")
    arm.write_text('#include <cstddef>\nextern "C" std::size_t HKCacheSize();\n' +
                   s[:a] + s[a:b].replace('128_MiB','HKCacheSize()').replace('512_MiB','HKCacheSize()') +
                   s[b:].replace('8_MiB','HKCacheSize()',1))
edit(core, '#include "core/loader/loader.h"' if '#include "core/loader/loader.h"' in core.read_text() else '#include "core/core.h"', '''#include "core/core.h"
#include "core/loader/loader.h"
extern "C" void HKArtwork(const char*, const void*, size_t);''')
edit(core, '    LibretroCore::Video::OnGameLoaded();', '''    if (!home && params.applet_id == Service::AM::AppletId::Application) {
        try {
            std::vector<u8> icon;
            if (g_system->GetAppLoader().ReadIcon(icon) == Loader::ResultStatus::Success)
                HKArtwork(path.c_str(), icon.data(), icon.size());
        } catch (...) {
            LOG_WARNING(Frontend, "Could not read optional Switch artwork");
        }
    }
    LibretroCore::Video::OnGameLoaded();''')
edit(core, '    return LoadGameInternal(g_game_path);', '''    try {
        return LoadGameInternal(g_game_path);
    } catch (const std::exception& e) {
        LOG_ERROR(Frontend, "Eden launch failed: {}", e.what());
        retro_message msg{"Launch failed. Check available memory, JIT and the game log.", 240};
        if (g_environ_cb) g_environ_cb(RETRO_ENVIRONMENT_SET_MESSAGE, &msg);
        return false;
    }''')
edit(bridge, '        if (!strcmp(key, "eden_resolution")) {', '''        if (!strcmp(key, "eden_resolution")) {''')
edit(bridge, '            if ([s isEqualToString:@"1x"])', '''            if ([s isEqualToString:@"1.25x"]) return "1.25x";
            if ([s isEqualToString:@"1.5x"]) return "1.5x";
            if ([s isEqualToString:@"1x"])''')
edit(core, '        if (std::strcmp(value, "0.25x") == 0) {', '''        if (std::strcmp(value, "1.25x") == 0) {
            resolution = Settings::ResolutionSetup::Res5_4X;
        } else if (std::strcmp(value, "1.5x") == 0) {
            resolution = Settings::ResolutionSetup::Res3_2X;
        } else if (std::strcmp(value, "0.25x") == 0) {''')
edit(core, '    Settings::values.resolution_setup.SetValue(resolution);', '''    Settings::values.resolution_setup.SetValue(resolution);
    Settings::values.use_disk_shader_cache.SetValue(ReadBoolOption("eden_cache", true));
    Settings::values.use_asynchronous_shaders.SetValue(ReadBoolOption("eden_async_shaders", false));
    Settings::values.async_presentation.SetValue(ReadBoolOption("eden_present", true));
    Settings::values.gpu_accuracy.SetValue(ReadBoolOption("eden_accurate", true)
        ? Settings::GpuAccuracy::High : Settings::GpuAccuracy::Low);''')
edit(bridge, '        if (!strcmp(key, "eden_use_docked")', '''        if (!strcmp(key, "eden_cache") || !strcmp(key, "eden_async_shaders") ||
            !strcmp(key, "eden_present") || !strcmp(key, "eden_accurate")) {
            NSNumber *v = [prefs objectForKey:[NSString stringWithUTF8String:key]];
            if (v) return v.boolValue ? "Enabled" : "Disabled";
            return !strcmp(key, "eden_async_shaders") ? "Disabled" : "Enabled";
        }
        if (!strcmp(key, "eden_use_docked")''')
for name in ['SwitchOptions.swift', 'Firmware.swift']:
    (app / name).write_bytes((base / name).read_bytes())
edit(content, '                importSection', '''                SwitchOptions()
                importSection''')
edit(content, '"0.75x", "1x", "2x"', '"0.75x", "1x", "1.25x", "1.5x", "2x"')
edit(content, '    @State private var importKind:', '''    @State private var installing = false
    @State private var importKind:''')
edit(content, '        .navigationViewStyle(.stack)', '''        .navigationViewStyle(.stack)
        .disabled(installing || session.phase == .stopping)
        .overlay {
            if installing { ProgressView("Installing firmware…").padding().background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14)) }
        }
        .onAppear {
            library.refresh()
            guard let path = HKPendingGame() else { return }
            if let game = library.games.first(where: { $0.url.path == path }) {
                DispatchQueue.main.async { session.start(game) }
            } else { importReport = "This file is unavailable. Import it again from Files." }
        }''')
edit(content, 'Label("Install prod.keys"', 'Label("Install prod.keys and title.keys"')
edit(content, 'Label("Install firmware (NCAs)"', 'Label("Install firmware (ZIP or NCAs)"')
edit(content, 'var allowsMultiple: Bool { self != .keys }','var allowsMultiple: Bool { true }')
edit(content, '            importReport = DocumentImport.installFirmware(from: urls)', '''            guard !installing else { return }
            installing = true
            Task {
                let result = await Task.detached(priority: .userInitiated) { SwitchFirmware.install(urls) }.value
                installing = false
                importReport = result
            }''')
edit(content, '        case .firmware:\n            return [.data]', '        case .firmware:\n            return [.zip, .data]')
edit(content, '            Text("Keys and firmware can also be dropped straight into \\(EdenPaths.filesAppHint).")', '''            Text("Select both key files together. Firmware ZIPs can contain nested folders. Games also appear in Hinoki’s LiveArea.")''')
doc = app / 'DocumentImport.swift'
edit(doc, '            guard accepted.contains(name.lowercased()) else {','''            let name = name.lowercased()
            guard accepted.contains(name) else {''')
edit(doc, '            let name = url.lastPathComponent\n            let name = name.lowercased()', '            let name = url.lastPathComponent.lowercased()')
edit(doc, '''                if fm.fileExists(atPath: staging.path) {
                    try fm.removeItem(at: staging)
                }
                try fm.copyItem(at: url, to: staging)''', '''                let info = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                guard info.isRegularFile == true, let bytes = info.fileSize, bytes > 0, bytes <= 16 * 1024 * 1024 else {
                    rejected.append(name)
                    continue
                }
                let data = try Data(contentsOf: url)
                if name.hasSuffix(".keys") && !data.contains(61) {
                    rejected.append(name)
                    continue
                }
                try data.write(to: staging, options: .atomic)''')
edit(session, '            phase = .running', '''            if phase != .running, let file = currentGame?.url.lastPathComponent {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "eden.last." + file)
            }
            phase = .running''')
edit(bridge, '    if (AudioQueueStart(outputQueue, NULL)) CloseOutput();', '''    NSNumber *gain = [NSUserDefaults.standardUserDefaults objectForKey:@"eden_volume"];
    AudioQueueSetParameter(outputQueue, kAudioQueueParam_Volume, gain ? fminf(1, fmaxf(0, gain.floatValue)) : 0.8f);
    if (AudioQueueStart(outputQueue, NULL)) CloseOutput();''')
play = app / 'EmulationView.swift'
src = play.read_text()
src = src[:src.index('struct TouchControls: View')]
src = src.replace('            TouchControls()', '            OnScreenControlLayer()\n                .ignoresSafeArea()')
src = src[:src.index('        .onTapGesture(count: 2)')] + '    }\n\n' + src[src.index('    private var hud:'):]
src = src.replace('                hud\n','                hud.frame(maxWidth: 300)\n').replace('            Spacer()\n\n            // Labelled','''            Spacer()
            Button { showOverlay.toggle() } label: {
                Image(systemName: showOverlay ? "gamecontroller.fill" : "gamecontroller")
            }.accessibilityLabel("Toggle touch controls")

            // Labelled''')
play.write_text(src)
edit(jit, '    var detail: String {', '''    var detail: String {
        if HKPoolMode() {
            return HKReady() ? "Eden uses Hinoki’s shared JIT memory for this session." : "Enable JIT in Hinoki and return to this screen."
        }''')
edit(content, '                session.jitRefusal = jit.status','''                if session.phase == .idle { jit.recheck() }
                session.jitRefusal = jit.status''')
edit(content, '                    Toggle("MetalFX Spatial"', '''                    Button("2D performance preset") {
                        scale = "1x"
                        fx = false
                        fg = false
                        docked = false
                        multi = true
                        asyncGPU = true
                        let prefs = UserDefaults.standard
                        prefs.set(true, forKey: "eden_cache")
                        prefs.set(true, forKey: "eden_present")
                        prefs.set(false, forKey: "eden_async_shaders")
                        prefs.set(true, forKey: "eden_accurate")
                    }
                    Toggle("MetalFX Spatial"''')
play.write_text(play.read_text().split('// MARK: - on-screen controls')[0])
