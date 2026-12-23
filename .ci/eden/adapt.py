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
edit(bridge, '            EdenWaitWhileHidden();', '            CloseOutput();\n            EdenWaitWhileHidden();')
edit(bridge, '            window_start = EdenNowSeconds();', '\n            OpenOutput();\n            window_start = EdenNowSeconds();')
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

# Frame dupe: Eden presents straight to the CAMetalLayer through MoltenVK, so the frontend never needs the
# pixels. Without this answer the core assumes it cannot dupe and copies EVERY frame back from the GPU
# (retro_video.cpp ReadbackWanted: a scheduler Finish, a ~4 MB swizzle and unswizzle), then the bridge
# throws the copy away. That stall was most of the lag in light games.
edit(bridge, "    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME: {", """    case RETRO_ENVIRONMENT_GET_CAN_DUPE: {
        bool *dupe = (bool *)data;
        if (dupe != NULL) {
            *dupe = true;
        }
        return true;
    }

    case RETRO_ENVIRONMENT_SET_SUPPORT_NO_GAME: {""")

# The app shows the game's pictures as the Metal textures they are (CompositeForApp below)
edit(Path("src/video_core/vulkan_common/vulkan_device.h"), "#define FOR_EACH_VK_EXTENSION(EXTENSION)                                                           \\\n",
     """#ifndef VK_EXT_METAL_OBJECTS_EXTENSION_NAME
#define VK_EXT_METAL_OBJECTS_EXTENSION_NAME "VK_EXT_metal_objects"
#endif
#define FOR_EACH_VK_EXTENSION(EXTENSION)                                                           \\
    EXTENSION(EXT, METAL_OBJECTS, metal_objects)                                                   \\
""")
# Optional presentation bridge. Leave direct MoltenVK untouched by default.
layer = bridge.parent / "EdenMetalLayerView.m"
(bridge.parent / "Presenter.m").write_text((Path(__file__).parent / "Presenter.m").read_text())
edit(layer, '    const CGSize px = self.physicalPixelSize;', '''    extern void HKLayout(CALayer *);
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
    // Pictures for the app's display: drawn here, shown there, as the same Metal texture
    Frame bridge_frames[6]{};
    unsigned capture_phase{};
    PFN_vkVoidFunction bridge_export{};
    bool bridge_failed{};
    std::unique_ptr<Common::ThreadWorker> bridge_worker;
    bool CompositeForApp(std::span<const Tegra::FramebufferConfig> framebuffers);""")
edit(vk.with_suffix(".h"), "#include <memory>", '#include <memory>\n#include "common/thread_worker.h"')
edit(vk, 'namespace Vulkan {\nnamespace {', '''extern "C" bool HKEnabled();
extern "C" void HKGiveUp();
extern "C" void HKPictureSize(unsigned, unsigned, unsigned*, unsigned*);
extern "C" int HKTakeSlot();
extern "C" void HKReturnSlot(int);
extern "C" void HKShow(int, void*, long long);
#ifdef __APPLE__
using HKExportTexture = VkExportMetalTextureInfoEXT;
using HKExportObjects = VkExportMetalObjectsInfoEXT;
#else // (only so that the core can be built and tested on other systems)
struct HKExportTexture {
    VkStructureType sType;
    const void* pNext;
    VkImage image;
    VkImageView imageView;
    VkBufferView bufferView;
    VkImageAspectFlagBits plane;
    void* mtlTexture;
};
struct HKExportObjects {
    VkStructureType sType;
    const void* pNext;
};
#endif
namespace Vulkan {
namespace {''')
edit(vk, 'RendererVulkan::~RendererVulkan() {', '''RendererVulkan::~RendererVulkan() {
    if (bridge_worker) bridge_worker->WaitForRequests();''')
edit(vk, 'void RendererVulkan::Composite(', '''// Draws the picture into a texture the app shows with MetalFX and frame generation (nothing goes
// through the CPU). False: the app has no display of its own, or it can't have the texture.
bool RendererVulkan::CompositeForApp(std::span<const Tegra::FramebufferConfig> framebuffers) {
    if (bridge_failed || !HKEnabled() || swapchain.GetImageFormat() != VK_FORMAT_B8G8R8A8_UNORM) return false;
    if (!bridge_export) {
        bridge_export = device.GetDispatchLoader().vkGetDeviceProcAddr(*device.GetLogical(), "vkExportMetalObjectsEXT");
        if (!bridge_export) {
            LOG_ERROR(Render_Vulkan, "MoltenVK does not hand out its textures: the core shows the pictures");
            bridge_failed = true;
            HKGiveUp();
            return false;
        }
        bridge_worker = std::make_unique<Common::ThreadWorker>(1, "Switch display");
    }
    const int index = HKTakeSlot();
    if (index < 0) {
        // Every picture is still on its way to the screen: this one is not needed
        scheduler.Flush();
        return true;
    }
    const auto handed_over = std::chrono::steady_clock::now();
    Frame& frame = bridge_frames[index];
    unsigned width = 1280, height = 720;
    const auto& up = Settings::values.resolution_info;
    HKPictureSize(framebuffers.empty() ? 1280u : up.ScaleUp(framebuffers.front().width),
                  framebuffers.empty() ? 720u : up.ScaleUp(framebuffers.front().height), &width, &height);
    scheduler.RequestOutsideRenderPassOperationContext();
    blit_swapchain.DrawToFrame(device, rasterizer, &frame, framebuffers, Layout::DefaultFrameLayout(width, height),
                               6, swapchain.GetImageViewFormat());
    HKExportTexture texture{};
    texture.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_TEXTURE_INFO_EXT;
    texture.image = *frame.image;
    texture.plane = VK_IMAGE_ASPECT_COLOR_BIT;
    HKExportObjects objects{};
    objects.sType = VK_STRUCTURE_TYPE_EXPORT_METAL_OBJECTS_INFO_EXT;
    objects.pNext = &texture;
    reinterpret_cast<void(VKAPI_PTR*)(VkDevice, HKExportObjects*)>(bridge_export)(*device.GetLogical(), &objects);
    void* const picture = (void*)texture.mtlTexture;
    if (!picture) {
        LOG_ERROR(Render_Vulkan, "MoltenVK gave no texture: the core shows the pictures");
        bridge_failed = true;
        HKReturnSlot(index);
        HKGiveUp();
        scheduler.Flush();
        return true;
    }
    const auto tick = scheduler.Flush();
    bridge_worker->QueueWork([this, index, picture, tick, handed_over] {
        try {
            scheduler.Wait(tick);
            Common::HKAddTime(Common::hk_gpu_behind, handed_over);
        } catch (const std::exception& e) {
            LOG_ERROR(Render_Vulkan, "The picture was not finished: {}", e.what());
            HKReturnSlot(index);
            return;
        }
        if (HKCanPresent())
            HKShow(index, picture, std::chrono::duration_cast<std::chrono::nanoseconds>(handed_over.time_since_epoch()).count());
        else
            HKReturnSlot(index);
    });
    return true;
}

void RendererVulkan::Composite(''')
edit(vk, '    RenderScreenshot(framebuffers);', '''    RenderScreenshot(framebuffers);
    if (CompositeForApp(framebuffers)) {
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

bool HKPoolMode(void);
bool HKReady(void);
int HKUnpack(const char *, const char *);
""")
edit(root, 'public func edenController() -> UnsafeMutableRawPointer {\n    Unmanaged', '''public func edenController(_ host: UnsafeMutableRawPointer?, _ path: UnsafePointer<CChar>?, _ gameID: UnsafePointer<CChar>?) -> UnsafeMutableRawPointer {
    HKConfigure(host, gameID)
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
    Settings::values.use_asynchronous_shaders.SetValue(ReadBoolOption("eden_async_shaders", true));
    Settings::values.async_presentation.SetValue(ReadBoolOption("eden_present", true));
    // Phones get Eden's Android defaults (low GPU accuracy, no reactive flushing): the desktop ones it
    // falls back to on iOS cost a GPU sync per guest flush. High accuracy brings both back.
    const bool accurate_gpu = ReadBoolOption("eden_accurate", false);
    Settings::values.gpu_accuracy.SetValue(accurate_gpu ? Settings::GpuAccuracy::High : Settings::GpuAccuracy::Low);
    Settings::values.use_reactive_flushing.SetValue(accurate_gpu);''')
edit(bridge, '        if (!strcmp(key, "eden_use_docked")', '''        if (!strcmp(key, "eden_cache") || !strcmp(key, "eden_async_shaders") ||
            !strcmp(key, "eden_present") || !strcmp(key, "eden_accurate")) {
            NSNumber *v = [prefs objectForKey:[NSString stringWithUTF8String:key]];
            if (v) return v.boolValue ? "Enabled" : "Disabled";
            return !strcmp(key, "eden_accurate") ? "Disabled" : "Enabled";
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
                        prefs.set(true, forKey: "eden_async_shaders")
                        prefs.set(false, forKey: "eden_accurate")
                    }
                    Toggle("MetalFX Spatial"''')
play.write_text(play.read_text().split('// MARK: - on-screen controls')[0])

# No SDL in the core. Hinoki reads the controllers and plays the sound itself, and the app has an SDL of
# its own. This second one opened every controller again, polled them, and when a game closed it took
# the "game controller interaction" out of all of the app's views from the emulation thread, while the
# player was leaving the screen: the app crashed.
edit(Path("src/input_common/CMakeLists.txt"), """    target_link_libraries(input_common PRIVATE android)
else()
    target_sources(input_common PRIVATE
        drivers/joycon.cpp""", """    target_link_libraries(input_common PRIVATE android)
elseif (NOT IOS)
    target_sources(input_common PRIVATE
        drivers/joycon.cpp""")
edit(Path("src/audio_core/CMakeLists.txt"), """target_sources(audio_core PRIVATE
    sink/sdl3_sink.cpp
    sink/sdl3_sink.h)

target_link_libraries(audio_core PRIVATE SDL3::SDL3)
target_compile_definitions(audio_core PRIVATE HAVE_SDL3)
""", """if (NOT IOS)
    target_sources(audio_core PRIVATE
        sink/sdl3_sink.cpp
        sink/sdl3_sink.h)

    target_link_libraries(audio_core PRIVATE SDL3::SDL3)
    target_compile_definitions(audio_core PRIVATE HAVE_SDL3)
endif()
""")
edit(layer, '#import <QuartzCore/CAMetalLayer.h>', '#import <QuartzCore/CAMetalLayer.h>\n#import <Metal/Metal.h>')
edit(layer, '        self.opaque = YES;', '''        self.opaque = YES;
        self.metalLayer.device = MTLCreateSystemDefaultDevice();
        self.metalLayer.pixelFormat = MTLPixelFormatBGRA8Unorm;
        self.metalLayer.framebufferOnly = NO;''')

video = Path("src/video_core")
vk = video / "vulkan_common"
device = vk / "vulkan_device.cpp"
edit(vk / "vulkan_instance.cpp",
     'AreExtensionsSupported(dld, properties, std::array{VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME})',
     '''std::ranges::any_of(properties, [](const auto& p) {
            return std::strcmp(p.extensionName, VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME) == 0;
        })''')
edit(vk / "vulkan_instance.cpp", '#include <cstddef>', '#include <algorithm>\n#include <cstddef>')
wrapper = vk / "vulkan_wrapper.cpp"
edit(wrapper, '#include "video_core/vulkan_common/vulkan_wrapper.h"', '#include <cstring>\n#include "video_core/vulkan_common/vulkan_wrapper.h"')
edit(wrapper, 'constexpr VkFlags ci_flags{VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR};',
     '''VkFlags ci_flags{};
    for (u32 i = 0; i < extensions.size(); ++i) {
        if (std::strcmp(extensions.data()[i], VK_KHR_PORTABILITY_ENUMERATION_EXTENSION_NAME) == 0)
            ci_flags |= VK_INSTANCE_CREATE_ENUMERATE_PORTABILITY_BIT_KHR;
    }''')
edit(device, '    loaded_extensions.clear();', '''    loaded_extensions.clear();
    if (supported_extensions.contains("VK_KHR_portability_subset"))
        loaded_extensions.insert("VK_KHR_portability_subset");''')
# Driver properties aren't populated yet when the mandatory feature loop runs.
edit(device, 'if (IsMoltenVK() && (strcmp(#name', 'if ((properties.properties.vendorID == 0x106b || IsMoltenVK()) && (strcmp(#name')
edit(device, '    create(data.size(), data.empty() ? nullptr : data.data());', '''    try {
        create(data.size(), data.empty() ? nullptr : data.data());
    } catch (const vk::Exception& e) {
        if (e.GetResult() != VK_ERROR_INITIALIZATION_FAILED || data.empty()) throw;
        LOG_WARNING(Render_Vulkan, "Driver rejected the saved pipeline cache, rebuilding");
        create(0, nullptr);
    }''')
edit(vk / "vulkan_wrapper.h", '#include <exception>', '#include <exception>\n#include "common/logging.h"')
edit(vk / "vulkan_wrapper.h", '''inline void Check(VkResult result) {
    if (result != VK_SUCCESS) {''', '''inline void Check(VkResult result, const char* operation = __builtin_FUNCTION(), int line = __builtin_LINE()) {
    if (result != VK_SUCCESS) {
        if (result < 0) LOG_ERROR(Render_Vulkan, "{} at line {} returned {}", operation, line, static_cast<int>(result));''')
# Keep dispatch counts paired with the Metal-friendly group width.
compute = video / 'renderer_vulkan/vk_compute_pass.cpp'
for shader in ['vulkan_uint8.comp', 'vulkan_quad_indexed.comp']:
    edit(video / 'host_shaders' / shader, 'local_size_x = 1024', 'local_size_x = 256')
assert compute.read_text().count('DISPATCH_SIZE = 1024') == 2
compute.write_text(compute.read_text().replace('DISPATCH_SIZE = 1024', 'DISPATCH_SIZE = 256'))
edit(compute, 'device_.IsSubgroupFeatureSupported(VK_SUBGROUP_FEATURE_BASIC_BIT)',
     '!device_.IsMoltenVK() && device_.IsSubgroupFeatureSupported(VK_SUBGROUP_FEATURE_BASIC_BIT)')
edit(compute, '    pipeline = device.GetLogical().CreateComputePipeline(', '''    try {
    pipeline = device.GetLogical().CreateComputePipeline(''')
edit(compute, '    }, device.StaticPipelineCache());', '''    }, device.StaticPipelineCache());
    } catch (const vk::Exception&) {
        LOG_ERROR(Render_Vulkan, "Startup compute pass failed ({} words, first binding count {})", code.size(), bindings.size());
        throw;
    }''')
# Apple GPUs already have ASTC. Avoid compiling the software ASTC shader there.
edit(video / 'renderer_vulkan/vk_texture_cache.cpp',
     'if (Settings::values.accelerate_astc.GetValue() == Settings::AstcDecodeMode::Gpu) {',
     'if (!device.IsOptimalAstcSupported() && Settings::values.accelerate_astc.GetValue() == Settings::AstcDecodeMode::Gpu) {')
edit(core, '    Settings::values.use_disk_shader_cache.SetValue(ReadBoolOption', '''    Settings::values.accelerate_astc.SetValue(Settings::AstcDecodeMode::Cpu);
    Settings::values.use_disk_shader_cache.SetValue(ReadBoolOption''')
edit(core, 'Settings::values.log_flush_line.SetValue(false);', 'Settings::values.log_flush_line.SetValue(true);')
edit(core, '    g_system->RegisterHostThread();', '    Settings::values.log_flush_line.SetValue(false);\n    g_system->RegisterHostThread();')

pad = app / 'TouchControlLayout.swift'
edit(pad, 'Key.scale: 1.0', 'Key.scale: 0.75')
edit(pad, 'forKey: Key.scale), 0.7)', 'forKey: Key.scale), 0.6)')
edit(pad, 'let scale = deviceScale * userScale', '''let scale = deviceScale * userScale
        let spacing = deviceScale * max(0.87, userScale)''')
for axis in ['x','y']:
    edit(pad, 'spec.inset.' + axis + ' * scale', 'spec.inset.' + axis + ' * spacing')
edit(pad, 'let slop = hitSlop * scale', 'let slop = max(hitSlop * scale, (44 - min(size.width, size.height)) / 2)')

library = app / "GameLibrary.swift"
edit(library, 'games = found.sorted', '''var seen = Set<String>()
        games = found.filter { seen.insert($0.url.standardizedFileURL.path).inserted }.sorted''')
edit(library, 'func addBookmark(for url: URL) {', '''func addBookmark(for url: URL) -> Bool {
        guard Self.supportedExtensions.contains(url.pathExtension.lowercased()) else { return false }
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard FileManager.default.isReadableFile(atPath: url.path),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) == true else { return false }''')
edit(library, '            all.append(data)', '            if !all.contains(data) { all.append(data) }')
edit(library, '            refresh()\n        } catch {', """            refresh()
            return games.contains { $0.url.standardizedFileURL.path == url.standardizedFileURL.path }
        } catch {
            return false""")
edit(library, r'            lastError = "Could not remember that file: \(error.localizedDescription)"', '')
edit(library, 'continue   // the file is gone; drop the bookmark', 'surviving.append(data) // a file provider may be temporarily offline\n                continue')
edit(content, 'Label("Add a game"', 'Label("Import game (NSP, XCI…)"')
edit(content, 'return [UTType(exportedAs: "dev.edenios.switch-rom"), .data]', 'return ["nsp", "xci"].compactMap { UTType(filenameExtension: $0) } + [.data]')
edit(content, r'''            for url in urls { library.addBookmark(for: url) }
            importReport = "Added \(urls.count) game\(urls.count == 1 ? "" : "s")."''', r'''            let before = library.games.count
            let accepted = urls.filter { library.addBookmark(for: $0) }.count
            let added = min(accepted, max(0, library.games.count - before))
            var report = "Imported \(added) Switch game(s) into LiveArea."
            if accepted > added { report += " Already present: \(accepted - added)." }
            if accepted < urls.count { report += " Could not open \(urls.count - accepted) file(s). Choose readable NSP or XCI files." }
            importReport = report''')

# The local Service::Process still owns a KProcess until the applet manager
# takes it. Its destructor closes/removes the handle and needs a live kernel.
edit(Path('src/core/core.cpp'), '''            ShutdownMainProcess();
            return init_result;''', '''            process.reset();
            ShutdownMainProcess();
            return init_result;''')
edit(core, '        const auto why = LibretroCore::Content::DescribeLoadFailure(result);', '''        if (result == Core::SystemResultStatus::ErrorVideoCore && g_environ_cb) {
            retro_message msg{"Eden could not initialize graphics. See the Vulkan error in eden_log.txt.", 300};
            g_environ_cb(RETRO_ENVIRONMENT_SET_MESSAGE, &msg);
        }
        const auto why = LibretroCore::Content::DescribeLoadFailure(result);''')

# Local Hinoki files already have sandbox access. Only release a scope we acquired.
edit(session, '''            guard game.url.startAccessingSecurityScopedResource() else {
                phase = .failed("iOS refused access to that file. Re-import it from Files.")
                return
            }
            scopedURL = game.url''', '''            if game.url.startAccessingSecurityScopedResource() {
                scopedURL = game.url
            } else if !FileManager.default.isReadableFile(atPath: game.url.path) {
                phase = .failed("iOS refused access to that file. Re-import it from Files.")
                return
            }''')

(app / 'DirectPlayer.swift').write_bytes((base / 'DirectPlayer.swift').read_bytes())
edit(root, 'rootView: EdenApp()', 'rootView: EdenApp(path: path.map { String(cString: $0) })')
edit(root, '    init() {', '''    let launchPath: String?
    init(path: String?) {
        launchPath = path''')
edit(root, '''            ContentView()
                .environmentObject(session)
                .environmentObject(jit)
                .preferredColorScheme(.dark)
        }''', '''            if let path = launchPath {
                DirectPlayer(path: path)
            } else {
                ContentView()
            }
        }
        .environmentObject(session)
        .environmentObject(jit)
        .preferredColorScheme(.dark)''')
# Settings no longer double as a second game library.
edit(content, '                gamesSection', '')
s = content.read_text()
content.write_text(s[:s.index('    private var gamesSection:')] + s[s.index('    private var importSection:'):])
edit(bridge, '        NSUserDefaults *prefs = NSUserDefaults.standardUserDefaults;', '        extern id HKOption(NSString *);')
edit(bridge, '[prefs stringForKey:@"eden_resolution"]', 'HKOption(@"eden_resolution")')
assert bridge.read_text().count('[prefs objectForKey:[NSString stringWithUTF8String:key]]') == 2
bridge.write_text(bridge.read_text().replace('[prefs objectForKey:[NSString stringWithUTF8String:key]]',
                                            'HKOption([NSString stringWithUTF8String:key])'))
edit(session, '        currentGame = game', '''        NotificationCenter.default.post(name: Notification.Name("HinokiSwitchPlayback"), object: NSNumber(value: true))
        currentGame = game''')
edit(session, '                self.phase = .idle', '''                self.phase = .idle
                NotificationCenter.default.post(name: Notification.Name("HinokiSwitchPlayback"), object: NSNumber(value: false))''')
edit(session, '''        status = readStatus()
        iterationsPerSecond = eden_bridge_iterations_per_second()''', '''        let latest = readStatus()
        if latest != status { status = latest }
        let rate = eden_bridge_iterations_per_second()
        if rate != iterationsPerSecond { iterationsPerSecond = rate }''')
edit(session, '            phase = .running', '            if phase != .running { phase = .running }')
edit(session, '            phase = .starting', '            if phase != .starting { phase = .starting }')
# Driver cache serialization fails on the bundled MoltenVK. Keep the in-memory
# pipeline cache and Eden's independent disk shader cache.
edit(device, 'owns_static_pipeline_cache = surface != VkSurfaceKHR{};',
     'owns_static_pipeline_cache = !IsMoltenVK() && surface != VkSurfaceKHR{};')
# NONE means an unused render target. Preserve the existing placeholder format.
edit(video / 'surface.cpp', '    case Tegra::RenderTargetFormat::R32G32B32A32_FLOAT:',
     '''    case Tegra::RenderTargetFormat::NONE:
        return PixelFormat::A8B8G8R8_UNORM;
    case Tegra::RenderTargetFormat::R32G32B32A32_FLOAT:''')

# Compact overlay. Keep the controls mounted and release held input before hiding.
edit(play, '    @State private var showOverlay = true', '''    @State private var showOverlay = true
    @AppStorage("eden.showRate") private var showRate = false''')
s = play.read_text()
a = s.index('            OnScreenControlLayer()')
b = s.index('// MARK: - the surface',a)
play.write_text(s[:a]+'''            if showOverlay {
                OnScreenControlLayer().ignoresSafeArea()
            }
            VStack(spacing: 1) {
                Menu {
                    Button(showOverlay ? "Hide controls" : "Show controls") { showOverlay.toggle() }
                    Toggle("Show emulation rate", isOn: $showRate)
                    Button("Stop game", role: .destructive) { session.stop() }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.headline)
                        .frame(width: 38, height: 26)
                        .background(Color.black.opacity(0.56), in: Capsule())
                        .foregroundColor(.white.opacity(0.78))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Game menu")
                if showRate {
                    Text(session.rateDescription).font(.caption2.monospacedDigit())
                        .padding(4).background(Color.black.opacity(0.65), in: Capsule())
                }
                Spacer()
            }
        }
        .statusBarHidden(true)
        .task { await session.startWhenVisible() }
    }
}

''' +s[b:])

edit(pad, '        landscape ? landscapeSpecs() : portraitSpecs()', '''        let base = landscape ? landscapeSpecs() : portraitSpecs()
        let prefs = UserDefaults.standard
        let flip = prefs.object(forKey: "eden.directionsOutside") as? Bool ?? true
        let split = prefs.object(forKey: "eden.splitDirections") as? Bool ?? true
        let stick = landscape ? CGPoint(x: 100, y: 106) : CGPoint(x: 84, y: 226)
        let directions = landscape ? CGPoint(x: 232, y: 82) : CGPoint(x: 82, y: 92)
        var result: [PadControlSpec] = []
        for spec in base {
            switch spec.kind {
            case .stick(let index) where index == RetroPadID.analogLeft && flip:
                result.append(PadControlSpec(kind: spec.kind, shape: .circle, label: "",
                    anchor: .bottomLeading, inset: directions, size: spec.size))
            case .dpad:
                let anchor = flip ? stick : directions
                if split {
                    let buttons: [(UInt32, String, CGFloat, CGFloat)] = [
                        (RetroPadID.up, "▲", 0, 43), (RetroPadID.down, "▼", 0, -43),
                        (RetroPadID.left, "◀", -43, 0), (RetroPadID.right, "▶", 43, 0)
                    ]
                    for (id, label, dx, dy) in buttons {
                        result.append(PadControlSpec(kind: .button(id), shape: .circle, label: label,
                            anchor: .bottomLeading, inset: CGPoint(x: anchor.x + dx, y: anchor.y + dy),
                            size: CGSize(width: 51, height: 51)))
                    }
                } else {
                    result.append(PadControlSpec(kind: .dpad, shape: .cross, label: "",
                        anchor: .bottomLeading, inset: anchor, size: spec.size))
                }
            default: result.append(spec)
            }
        }
        return result''')
touch = app / 'OnScreenControlLayer.swift'
edit(touch, 'UIColor.white.withAlphaComponent(0.17 * alpha)', 'UIColor.black.withAlphaComponent(0.88 * alpha)')
edit(touch, 'UIColor.white.withAlphaComponent(0.45 * alpha)', 'UIColor.white.withAlphaComponent(0.30 * alpha)')
edit(touch, 'min(1.0, 0.85 + alpha * 0.15)', 'min(0.83, alpha * 1.14)')
edit(touch, 'UIColor.white.withAlphaComponent(0.38 * alpha)', 'UIColor.black.withAlphaComponent(0.95 * alpha)')
edit(touch, 'UIColor.white.withAlphaComponent(0.6 * alpha)', 'UIColor.white.withAlphaComponent(0.44 * alpha)')
edit(touch, '''node.shape.fillColor = UIColor.white
            .withAlphaComponent((pressed ? 0.5 : 0.17) * alpha).cgColor''', '''node.shape.fillColor = (pressed ? UIColor.systemTeal : UIColor.black)
            .withAlphaComponent((pressed ? 0.98 : 0.88) * alpha).cgColor''')

# Match the Android frontend's manual provider. HOME's NS record list and
# AM application creator both look up programs through ContentProviderUnion.
edit(core, 'namespace LibretroCore {\n\n// Definitions', '''extern "C" void HKVisitLibrary(void (*)(const char*));
extern "C" void HKReleaseLibrary();
static std::unique_ptr<FileSys::ManualContentProvider> hk_library;

namespace LibretroCore {

// Definitions''')
edit(core, 'bool LoadGameInternal(const std::string& path) {', '''static void HKAddContainer(const char* path) {
    if (!path || !hk_library) return;
    try {
        const auto file = g_system->GetFilesystem()->OpenFile(std::string_view(path), FileSys::OpenMode::Read);
        if (!file || file->GetSize() < 1024) return;
        if (Loader::GuessFromFilename(file->GetName()) != Loader::FileType::NCA) {
            hk_library->AddEntriesFromContainer(file);
            return;
        }
        auto loader = Loader::GetLoader(*g_system, file);
        u64 id{};
        if (loader && loader->GetFileType() == Loader::FileType::NCA &&
            loader->ReadProgramId(id) == Loader::ResultStatus::Success && id &&
            (id & 0xfff) == 0 && id > 0x0100000000001fffull) {
            auto nca = std::make_unique<FileSys::NCA>(file);
            if (nca->GetStatus() == Loader::ResultStatus::Success &&
                nca->GetType() == FileSys::NCAContentType::Program)
                hk_library->AddEntry(FileSys::TitleType::Application, FileSys::ContentRecordType::Program, id, file);
        }
    } catch (const std::exception& e) {
        LOG_WARNING(Frontend, "Skipping unreadable HOME title: {}", e.what());
    }
}

bool LoadGameInternal(const std::string& path) {''')
edit(core, '    g_system.reset();', '''    g_system.reset();
    hk_library.reset();
    HKReleaseLibrary();''')
edit(core, '    g_system->SetFilesystem(std::make_shared<FileSys::RealVfsFilesystem>());', '''    hk_library.reset();
    HKReleaseLibrary();
    g_system->SetFilesystem(std::make_shared<FileSys::RealVfsFilesystem>());''')
edit(core, '        if (!nca || !nca->GetBaseFile()) {', '''        if (!nca || nca->GetStatus() != Loader::ResultStatus::Success || !nca->GetBaseFile() ||
            nca->GetType() != FileSys::NCAContentType::Program || nca->GetTitleId() != params.program_id ||
            !nca->GetExeFS()) {''')
edit(core, '        target = nca->GetBaseFile()->GetFullPath();', '''        if (home) {
            auto version = nand->GetEntry(0x0100000000000809ULL, FileSys::ContentRecordType::Data);
            auto mii = nand->GetEntry(static_cast<u64>(AppletProgramId::MiiEdit), FileSys::ContentRecordType::Program);
            if (!version || version->GetStatus() != Loader::ResultStatus::Success || !version->GetRomFS() ||
                !mii || mii->GetStatus() != Loader::ResultStatus::Success || !mii->GetExeFS()) {
                retro_message msg{"Incomplete or unreadable system firmware. Install a complete firmware archive and matching keys.", 300};
                if (g_environ_cb) g_environ_cb(RETRO_ENVIRONMENT_SET_MESSAGE, &msg);
                return false;
            }
            hk_library = std::make_unique<FileSys::ManualContentProvider>();
            g_system->RegisterContentProvider(FileSys::ContentProviderUnionSlot::FrontendManual, hk_library.get());
            HKVisitLibrary(HKAddContainer);
            auto games = hk_library->ListEntriesFilter(FileSys::TitleType::Application, FileSys::ContentRecordType::Program, std::nullopt);
            LOG_WARNING(Frontend, "HOME library registered {} application programs", games.size());
        }
        target = nca->GetFullPath();''')
# Reuse the registered VFS program instead of reopening a synthetic path
# (split firmware files can have no standalone host file).
system = Path('src/core/core.cpp')
edit(system, '        const auto file = GetGameFileFromPath(virtual_filesystem, filepath);', '''        FileSys::VirtualFile file;
        if (params.applet_id == Service::AM::AppletId::QLaunch ||
            params.applet_id == Service::AM::AppletId::MiiEdit) {
            auto* nand = fs_controller.GetSystemNANDContents();
            if (nand) file = nand->GetEntryRaw(params.program_id, FileSys::ContentRecordType::Program);
        } else {
            file = GetGameFileFromPath(virtual_filesystem, filepath);
        }
        if (!file) {
            ShutdownMainProcess();
            return SystemResultStatus::ErrorGetLoader;
        }''')
edit(system, '        if (!app_loader) {\n            LOG_CRITICAL(Core, "Failed to obtain loader', '''        if (!app_loader || !process || !process->GetHandle()) {
            process.reset();
            ShutdownMainProcess();
            LOG_CRITICAL(Core, "Failed to obtain loader''')

# Accumulate 800-frame audio ticks independently of video cadence. Bound catch-up
# after an interruption so a suspended session never produces seconds of stale PCM.
edit(core, '''    LibretroCore::Audio::Pump(g_audio_batch_cb);
    LibretroCore::Video::Present();''', '''    using AudioClock = std::chrono::steady_clock;
    constexpr auto tick = std::chrono::nanoseconds{16666667};
    const auto now = AudioClock::now();
    static thread_local auto next_audio = now;
    if (now - next_audio > tick * 4) next_audio = now;
    for (int i = 0; i < 4 && next_audio <= now; ++i) {
        LibretroCore::Audio::Pump(g_audio_batch_cb);
        next_audio += tick;
    }
    LibretroCore::Video::Present();''')
edit(core, '    Settings::values.use_speed_limit.SetValue(', '''    Settings::values.audio_muted.SetValue(false);
    Settings::values.volume.SetValue(100);
    Settings::values.use_speed_limit.SetValue(''')
edit(bridge, 'if (!strcmp(key, "eden_cache") ||', 'if (!strcmp(key, "eden_speed_limit") || !strcmp(key, "eden_cache") ||')
edit(bridge, '''    (void)left;
    (void)right;''', '''    const int16_t sample[] = {left, right};
    EdenAudioSampleBatchCB(sample, 1);''')
edit(content, '    private func launchSystem(_ name: String) {', '''    @AppStorage("switch.home.library") private var homeLibrary = true
    private func launchSystem(_ name: String) {
        guard session.phase == .idle, !installing else { return }
        let firmware = (try? FileManager.default.contentsOfDirectory(at: EdenPaths.firmwareDirectory,
                              includingPropertiesForKeys: nil, options: .skipsHiddenFiles)) ?? []
        guard !firmware.isEmpty else {
            importReport = "Install Nintendo Switch firmware and matching keys first."
            return
        }''')
edit(content, '                    Button("HOME Menu") { launchSystem("HOME") }', '''                    Button { launchSystem("HOME") } label: {
                        Label("Start HOME Menu", systemImage: "house.fill")
                    }
                    Toggle("Show Hinoki games in HOME", isOn: $homeLibrary)''')
edit(content, 'Requires installed firmware and matching keys. Applet support is experimental.',
     'Requires installed firmware and matching keys. HOME reads local NSP and XCI base games on launch. Games use their original names and icons. Experimental.')
edit(content, '        .fullScreenCover(isPresented: .constant(session.isRunning || session.phase == .starting)) {', '''        .fullScreenCover(isPresented: Binding(get: {
            session.isRunning || session.phase == .starting || session.phase == .stopping
        }, set: { _ in })) {''')
edit(content, '            EmulationView()\n                .environmentObject(session)', '''            ZStack {
                if session.phase == .stopping {
                    ProgressView("Closing…")
                } else {
                    EmulationView().environmentObject(session)
                }
            }
            .interactiveDismissDisabled()''')
edit(content, '            .navigationTitle("Eden")', '            .navigationTitle("Nintendo Switch")')
edit(content, 'Eden iOS source and license', 'Emulator source and license')
edit(content, 'Eden has no interpreter. Without JIT there is no emulation at all.', 'Enable JIT for Hinoki to start Nintendo Switch software.')
edit(core, 'Eden could not initialize graphics.', 'Nintendo Switch graphics could not start.')
edit(core, 'Eden: decryption keys missing - install prod.keys', 'Nintendo Switch keys missing. Install prod.keys.')
edit(jit, '''            return "Eden-TrollStore.ipa for a TrollStore install; Eden.ipa for a "
                 + "sideload where a debugger attaches at launch."''', '''            return "Enable JIT for Hinoki before opening Nintendo Switch."''')
# Keep on-disk directories, preference keys and source URLs unchanged.
import re
for ui in [jit, guide, app / 'FirmwareSetupView.swift', app / 'EdenSetupModel.swift']:
    ui.write_text(re.sub(r'\bEden\b', 'Hinoki', ui.read_text()))

# Deliver HOME on the emulation thread, never through a dangling UIKit pointer.
header.write_text(header.read_text() + "\nvoid HKHomeButton(void);\n")
edit(core, 'extern "C" void HKReleaseLibrary();', '''#include "core/hle/service/am/window_system.h"
extern "C" void HKReleaseLibrary();
static std::atomic_bool hk_press_home{false};
extern "C" void HKHomeButton() { hk_press_home.store(true); }''')
edit(core, '    const bool home = path.ends_with("/HOME.applet");', '''    hk_press_home.store(false);
    const bool home = path.ends_with("/HOME.applet");''')
edit(core, '    using AudioClock = std::chrono::steady_clock;', '''    if (hk_press_home.exchange(false) && hk_library && !g_system->IsShuttingDown()) {
        if (auto* windows = g_system->GetAppletManager().GetWindowSystem())
            windows->OnHomeButtonPressed(Service::AM::ButtonPressDuration::ShortPressing);
    }
    using AudioClock = std::chrono::steady_clock;''')
edit(play, '                    Toggle("Show emulation rate"', '''                    if session.currentGame?.url.lastPathComponent == "HOME.applet" {
                        Button { HKHomeButton() } label: { Label("HOME button", systemImage: "house") }
                    }
                    Toggle("Show emulation rate"''')
edit(jit, 'Hinoki uses Hinoki’s shared JIT memory for this session.', 'Nintendo Switch is using Hinoki’s shared JIT memory.')

# Direct play should never scan every mounted volume or read unscoped metadata.
edit(library, '    private func resolveBookmarks() -> [GameEntry] {', '''    static func resolveLaunch(_ target: String) -> GameEntry? {
        let local = URL(fileURLWithPath: target, isDirectory: false)
        if local.deletingLastPathComponent().standardizedFileURL.path == EdenPaths.romsDirectory.standardizedFileURL.path {
            return GameEntry(url: local, needsSecurityScope: false, sizeBytes: 0)
        }
        for data in storedBookmarks() {
            var stale = false
            if let url = try? URL(resolvingBookmarkData: data, options: [], relativeTo: nil,
                                  bookmarkDataIsStale: &stale), url.standardizedFileURL.path == target {
                // Keep the original scoped URL. The session holds access through teardown.
                return GameEntry(url: url, needsSecurityScope: true, sizeBytes: 0)
            }
        }
        return nil
    }

    private func resolveBookmarks() -> [GameEntry] {''')
edit(library, '''            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            entries.append''', '''            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            let size = scoped ? ((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) : 0
            entries.append''')
edit(session, '''        let started = game.url.path.withCString { rom in
            EdenPaths.dataRootPath.withCString { root in''', '''        let started = game.url.withUnsafeFileSystemRepresentation { rom -> Bool in
            guard let rom else { return false }
            return EdenPaths.dataRootPath.withCString { root in''')
edit(bridge, '    extern void HKPrepare(void *);', '''    if (strlen(rom_path) >= sizeof(g.rom_path) || strlen(data_root) >= sizeof(g.data_root)) {
        EdenSetStatus("Path too long. Move the game closer to the root of the drive.");
        return false;
    }
    extern void HKPrepare(void *);''')
edit(bridge, '''        atomic_store(&g.state, EdenBridgeStateFailed);
        retro_deinit();''', '''        retro_deinit();
        atomic_store(&g.state, EdenBridgeStateFailed);''')

# Pin only the selected external image to this filesystem instance. Leave HOME,
# installed titles, NAND and ordinary files on the upstream VFS.
vfs = Path('src/core/file_sys/vfs')
(vfs / 'hinoki_drive.h').write_bytes((base / 'DriveReader.h').read_bytes())
vh = vfs / 'vfs_real.h'
vc = vfs / 'vfs_real.cpp'
edit(vh, '#pragma once', '#pragma once\n#include "hinoki_drive.h"')
edit(vh, '    RealVfsFilesystem();', '''    RealVfsFilesystem();
    std::shared_ptr<HKDriveReader> boot_image;
    std::string boot_path;''')
edit(vh, '    std::unique_ptr<FileReference> reference;', '''    std::unique_ptr<FileReference> reference;
    std::shared_ptr<HKDriveReader> drive;''')
edit(vc, 'size(size_), perms(perms_) {}', '''size(size_), perms(perms_) {
    if (perms == OpenMode::Read && base.boot_image && path == base.boot_path)
        drive = base.boot_image;
}''')
for signature, result in [('GetSize()', 'Size()'),
                          ('Read(u8* data, std::size_t length, std::size_t offset)', 'Read(data, length, offset)')]:
    start = 'std::size_t RealVfsFile::' + signature + ' const {'
    edit(vc, start, start + '\n    if (drive) return drive->' + result + ';')
edit(core, '    g_system->SetFilesystem(std::make_shared<FileSys::RealVfsFilesystem>());', '''    auto boot_fs = std::make_shared<FileSys::RealVfsFilesystem>();
    const auto& root_path = LibretroCore::g_data_root_override;
    if (!root_path.empty() && !path.starts_with(root_path + "/") && path.size() >= 4) {
        auto ext = path.substr(path.size() - 4);
        for (auto& c : ext) {
            if (c >= 'A' && c <= 'Z') c += 'a' - 'A';
        }
        if (ext == ".nsp" || ext == ".xci") {
            auto reader = std::make_shared<HKDriveReader>(path);
            if (!reader->Ready(ext == ".xci")) {
                retro_message msg{"Cannot read the complete game image. Reconnect the drive and check the file in Files.", 300};
                if (g_environ_cb) g_environ_cb(RETRO_ENVIRONMENT_SET_MESSAGE, &msg);
                LOG_ERROR(Frontend, "External {} preflight failed ({} bytes)", ext, reader->Size());
                return false;
            }
            reader->EnableCache();
            boot_fs->boot_image = std::move(reader);
            boot_fs->boot_path = path;
        }
    }
    g_system->SetFilesystem(boot_fs);''')

# Build 559: Oaknut threw when linking a page-table fallback over 32 KiB
# away. Keep the bit test local and use B for the deferred target. Like
# TBNZ this leaves NZCV alone, including on the unmarked fast path.
edit(dyn / 'backend/arm64/emit_arm64_memory.cpp',
     '        code.TBNZ(Xscratch0, *ctx.conf.page_table_marked_bit, *fallback);',
     '''        oaknut::Label unmarked;
        code.TBZ(Xscratch0, *ctx.conf.page_table_marked_bit, unmarked);
        code.B(*fallback);
        code.l(unmarked);''')

# Cap the presentation surface independently of the emulated resolution.
edit(layer, '    return CGSizeMake(self.bounds.size.width * scale, self.bounds.size.height * scale);',
'''    extern id HKOption(NSString *);
    CGFloat w = self.bounds.size.width * scale, h = self.bounds.size.height * scale;
    NSInteger limit = [HKOption(@"eden_output") integerValue];
    if (limit != 720 && limit != 900 && limit != 1080) return CGSizeMake(w, h);
    CGFloat factor = MIN(1.0, limit / MAX(1.0, MIN(w, h)));
    return CGSizeMake(round(w * factor), round(h * factor));''')
edit(bridge, '        if (!strcmp(key, "eden_resolution")) {', '''        if (!strcmp(key, "eden_filter")) {
            id filter = HKOption(@"eden_filter");
            if ([filter isEqual:@"fsr"]) return "fsr";
            if ([filter isEqual:@"nearest"]) return "nearest";
            return "linear";
        }
        if (!strcmp(key, "eden_resolution")) {''')
edit(core, '    Settings::values.resolution_setup.SetValue(resolution);', '''    const bool system_applet = g_game_path.ends_with(".applet");
    Settings::values.resolution_setup.SetValue(system_applet ? Settings::ResolutionSetup::Res1X : resolution);
    const char* filter = ReadStringOption("eden_filter");
    Settings::values.scaling_filter.SetValue(!system_applet && filter && std::strcmp(filter, "fsr") == 0 && !HKUpscales()
        ? Settings::ScalingFilter::Fsr
        : filter && std::strcmp(filter, "nearest") == 0 && !system_applet
            ? Settings::ScalingFilter::NearestNeighbor : Settings::ScalingFilter::Bilinear);''')
edit(core, 'extern "C" void HKArtwork', 'extern "C" bool HKUpscales();\nextern "C" void HKArtwork')
edit(bridge, '    HKPrepare(g.layer);', '''    extern void HKClear(void);
    if ([[NSString stringWithUTF8String:rom_path] hasSuffix:@".applet"]) HKClear();
    else HKPrepare(g.layer);''')
edit(content, '    @AppStorage("eden_fx")', '''    @AppStorage("eden_filter") private var filter = "linear"
    @AppStorage("eden_output") private var output = 900
    @AppStorage("eden_target") private var target = 0
    @AppStorage("eden_fx")''')
edit(content, '                    Toggle("MetalFX Spatial", isOn: $fx)', '''                    Button("Balanced handheld · FSR") {
                        scale = "0.75x"
                        filter = "fsr"
                        output = 900
                        fx = false
                        fg = false
                        docked = false
                        multi = true
                        asyncGPU = true
                        let prefs = UserDefaults.standard
                        for key in ["eden_cache", "eden_present", "eden_speed_limit"] { prefs.set(true, forKey: key) }
                        prefs.set(false, forKey: "eden_accurate")
                        prefs.set(true, forKey: "eden_async_shaders")
                    }
                    Picker("Output height", selection: $output) {
                        Text("Native").tag(0)
                        ForEach([720, 900, 1080], id: \\.self) { Text("\\($0)p").tag($0) }
                    }
                    if !fx {
                        Picker("Scaling filter", selection: $filter) {
                            Text("Bilinear").tag("linear")
                            Text("AMD FSR").tag("fsr")
                            Text("Nearest").tag("nearest")
                        }
                    }
                    Toggle("MetalFX Spatial", isOn: $fx)''')
edit(content, '                    Toggle("2× frame generation", isOn: $fg)', '''                    Toggle("Frame generation", isOn: $fg)
                    if fg && UIScreen.main.maximumFramesPerSecond >= 90 {
                        Picker("Frame generation target", selection: $target) {
                            Text("Automatic").tag(0)
                            Text("60 FPS").tag(60)
                            Text("90 FPS").tag(90)
                            Text("120 FPS").tag(120)
                        }
                    }''')
edit(content, 'Experimental 960 × 540 presentation bridge. Extra GPU copies can lower game speed. MetalFX targets 1600 × 900 on supported devices.',
     'MetalFX scales the game to the output height. Frame generation draws pictures between the game’s own, up to 60 or 120 per second. It smooths motion, does not make the game itself faster, and pauses when the device is hot.')
edit(content, '                        scale = "1x"', '''                        scale = "1x"
                        filter = "linear"
                        output = 900''')
edit(content, 'Start at 0.5x to reduce memory use.', 'Try Balanced handheld for 3D games. Use 0.5x and 720p for lower power.')

# Match the upstream GPU startup order. Without LoadDiskResources no per-title
# cache filename is initialized, even if use_disk_shader_cache was enabled.
edit(core, '#include "video_core/gpu.h"', '''#include "video_core/gpu.h"
#include "video_core/rasterizer_interface.h"
#include "video_core/renderer_base.h"''')
edit(core, '    g_system->RegisterExitCallback([] {', '''    if (params.applet_id == Service::AM::AppletId::Application &&
        Settings::values.use_disk_shader_cache.GetValue()) {
        const auto id = g_system->GetApplicationProcessProgramID();
        if (id) {
            g_system->Renderer().ReadRasterizer()->LoadDiskResources(
                id, std::stop_token{}, [](VideoCore::LoadCallbackStage, size_t, size_t) {});
        }
    }
    g_system->RegisterExitCallback([] {''')
edit(Path('src/video_core/renderer_vulkan/vk_pipeline_cache.cpp'), '    return max_core_threads;', '''    // Leave CPU time and transient shader memory for the emulator and audio.
    return std::min<size_t>(max_core_threads, 3);''')

# Count emulator composites, not libretro's 50 ms timeouts. The optional
# metal layer separately measures actual display callbacks including interpolation.
edit(core, '} // extern "C"', '''unsigned long long HKSourceFrames() {
    return g_emu_window ? g_emu_window->PresentedFrameCount() : 0;
}
} // extern "C"''')
edit(bridge, '    unsigned long long window_base = atomic_load(&g.iterations);', '''    extern unsigned long long HKSourceFrames(void);
    unsigned long long window_base = HKSourceFrames();''')
edit(bridge, '            window_base = atomic_load(&g.iterations);','            window_base = HKSourceFrames();')
edit(bridge, '            const unsigned long long count = atomic_load(&g.iterations);','            const unsigned long long count = HKSourceFrames();')
edit(bridge, '    atomic_fetch_add(&g.iterations, 1ULL);','')
header.write_text(header.read_text() + '\ndouble HKDisplayRate(void);\n')
s = session.read_text()
s = s[:s.index('    /// Frames-per-second text for the HUD')] + '''    var rateDescription: String {
        let output = HKDisplayRate()
        if output > 0 {
            return String(format: "%.0f source · %.0f shown", iterationsPerSecond, output)
        }
        return String(format: "%.0f source FPS", iterationsPerSecond)
    }
}
'''
session.write_text(s)
edit(session, '        if rate != iterationsPerSecond { iterationsPerSecond = rate }', '''        if rate != iterationsPerSecond || HKDisplayRate() > 0 {
            iterationsPerSecond = rate
        }''')
# HOME is a system applet. Isolate it from title graphics settings, validate
# the library before parsing containers, and provide a firmware-only startup.
edit(content, '                    Toggle("Show Hinoki games in HOME", isOn: $homeLibrary)', '''                    Toggle("Show Hinoki games in HOME", isOn: $homeLibrary)
                    if homeLibrary {
                        Button("Start HOME without library") { launchSystem("HOME-clean") }
                    }''')
edit(play, 'session.currentGame?.url.lastPathComponent == "HOME.applet"', '["HOME.applet", "HOME-clean.applet"].contains(session.currentGame?.url.lastPathComponent ?? "")')
edit(core, '    const bool home = path.ends_with("/HOME.applet");', '''    const bool clean_home = path.ends_with("/HOME-clean.applet");
    const bool home = clean_home || path.ends_with("/HOME.applet");''')
edit(core, '            HKVisitLibrary(HKAddContainer);', '''            LOG_WARNING(Frontend, "HOME firmware ready, clean boot {}", clean_home);
            if (!clean_home) HKVisitLibrary(HKAddContainer);''')
edit(core, '            hk_library->AddEntriesFromContainer(file);', '''            const auto kind = Loader::GuessFromFilename(file->GetName());
            if (kind != Loader::FileType::NSP && kind != Loader::FileType::XCI) return;
            HKDriveReader check(path);
            if (!check.Ready(kind == Loader::FileType::XCI)) {
                LOG_WARNING(Frontend, "HOME skipped an incomplete game image");
                return;
            }
            hk_library->AddEntriesFromContainer(file);''')
edit(core, '        target = nca->GetFullPath();', '''        // The core opens the program directly via GetEntryRaw for applets.
        // Keep the synthetic path instead of traversing a virtual parent chain.
        LOG_WARNING(Frontend, "Starting system applet {:016X}", params.program_id);''')
# (system applets keep high accuracy, the games' choice is accurate_gpu)
edit(core, '    const bool accurate_gpu = ReadBoolOption("eden_accurate", false);',
     '    const bool accurate_gpu = system_applet || ReadBoolOption("eden_accurate", false);')
edit(core, '    Settings::values.use_asynchronous_shaders.SetValue(ReadBoolOption("eden_async_shaders", true));','    Settings::values.use_asynchronous_shaders.SetValue(!system_applet && ReadBoolOption("eden_async_shaders", true));')
edit(core, '    Settings::values.log_flush_line.SetValue(false);', '''    if (home) LOG_WARNING(Frontend, "HOME loaded, starting GPU and guest");
    Settings::values.log_flush_line.SetValue(false);''')
edit(session, '    @Published private(set) var iterationsPerSecond: Double = 0', '''    @Published private(set) var iterationsPerSecond: Double = 0
    @Published private var shownRate: Double = 0''')
edit(session, '''        if rate != iterationsPerSecond || HKDisplayRate() > 0 {
            iterationsPerSecond = rate
        }''', '''        if rate.rounded() != iterationsPerSecond { iterationsPerSecond = rate.rounded() }
        let shown = HKDisplayRate().rounded()
        if shown != shownRate { shownRate = shown }''')
edit(session, '        let output = HKDisplayRate()', '        let output = shownRate')
edit(session, '                self.iterationsPerSecond = 0', '                self.iterationsPerSecond = 0\n                self.shownRate = 0')
edit(layer, '    NSInteger limit = [HKOption(@"eden_output") integerValue];', '''    id preference = HKOption(@"eden_output");
    NSInteger limit = preference ? [preference integerValue] : 900;''')
edit(content, 'private var scale = "0.5x"', 'private var scale = "0.75x"')
edit(bridge, '            return "0.5x";', '''            if ([s isEqualToString:@"0.5x"]) return "0.5x";
            return "0.75x";''')
edit(content, '                    Button("Balanced handheld · FSR") {', '''                    Button("Low power · 720p") {
                        scale = "0.5x"
                        filter = "linear"
                        output = 720
                        fg = false
                        fx = false
                        docked = false
                        multi = true
                        asyncGPU = true
                        let prefs = UserDefaults.standard
                        for key in ["eden_cache", "eden_present", "eden_speed_limit"] { prefs.set(true, forKey: key) }
                        prefs.set(false, forKey: "eden_accurate")
                        prefs.set(true, forKey: "eden_async_shaders")
                    }
                    Button("Balanced handheld · FSR") {''')
# Keep SwiftUI's sections short on older ViewBuilder implementations.
edit(content, '                    Picker("Output height", selection: $output) {', '''                }
                Section("Output and motion") {
                    Picker("Output height", selection: $output) {''')

# Frontend keyboard and pause gate. Visibility and quick menu are independent.
keyboard = Path('src/core/frontend/applets/software_keyboard.cpp')
s = keyboard.read_text()
keyboard.write_text('#include <algorithm>\n#include <mutex>\n' + s[:s.index('DefaultSoftwareKeyboardApplet::~')] + (base/'Keyboard.inc').read_text())
header.write_text(header.read_text()+'''
unsigned HKPromptID(void);
unsigned HKPromptValue(unsigned, unsigned, unsigned short *);
void HKReply(unsigned, const unsigned short *, unsigned, bool);
void HKMenuPause(bool);
unsigned long long HKFootprint(void);
''')
edit(core, 'extern "C" bool HKUpscales();', '''extern "C" void HKPumpPrompt();
extern "C" void HKHidePrompt();
extern "C" bool HKUpscales();''')
edit(core, '    if (hk_press_home.exchange(false)', '    HKPumpPrompt();\n    if (hk_press_home.exchange(false)')
edit(core, '    g_emu_window.reset();', '    HKHidePrompt();\n    g_emu_window.reset();')
edit(core, 'unsigned long long HKSourceFrames() {', '''void HKPauseGuest(bool pause) {
    if (!g_system || !g_game_loaded.load() || g_system->IsShuttingDown()) return;
    if (pause) {
        g_system->Pause();
    } else {
        g_system->Run();
    }
}
unsigned long long HKSourceFrames() {''')
edit(bridge, 'static void EdenWaitWhileHidden(void) {', '''#include <mach/mach.h>
unsigned long long HKFootprint(void) {
    task_vm_info_data_t vm = {0};
    mach_msg_type_number_t count = TASK_VM_INFO_COUNT;
    return task_info(mach_task_self(), TASK_VM_INFO, (task_info_t)&vm, &count) == KERN_SUCCESS ? vm.phys_footprint : 0;
}
extern void HKPauseGuest(bool);
static _Atomic bool menuPaused;
void HKMenuPause(bool pause) {
    EdenBridgeInitOnce();
    pthread_mutex_lock(&g.gate_mutex);
    atomic_store(&menuPaused, pause);
    pthread_cond_broadcast(&g.gate_cond);
    pthread_mutex_unlock(&g.gate_mutex);
}
static bool HKShouldPark(void) {
    return !atomic_load(&g.visible) || atomic_load(&menuPaused);
}
static void EdenWaitWhileHidden(void) {''')
edit(bridge, 'while (!atomic_load(&g.visible) && atomic_load(&g.should_run))', 'while (HKShouldPark() && atomic_load(&g.should_run))')
s = bridge.read_text()
a = s.index('        // HONEST LIMIT: this parks')
b = s.index('            window_start = EdenNowSeconds();',a)
bridge.write_text(s[:a]+'''        if (HKShouldPark()) {
            HKPauseGuest(true);
            CloseOutput();
            EdenWaitWhileHidden();
            if (!atomic_load(&g.should_run)) break;
            OpenOutput();
            HKPauseGuest(false);
'''+s[b:])
edit(bridge, '    atomic_store(&g.iterations, 0ULL);', '    atomic_store(&menuPaused, false);\n    atomic_store(&g.iterations, 0ULL);')

# HOME passes a byte span of packed 64-bit IDs, not one ID per byte.
ns = Path('src/core/hle/service/ns/read_only_application_control_data_interface.cpp')
s = ns.read_text()
a = s.index('    LOG_WARNING(Service_NS, "(stubbed)");', s.index('void IReadOnlyApplicationControlDataInterface::ListApplicationIcon('))
b = s.index('    auto async_value',a)
s = s[:a]+'''    const auto ids = ctx.ReadBuffer();
    const u64 count = ids.size() / sizeof(u64);
    auto transfer = ctx.GetObjectFromHandle<Kernel::KTransferMemory>(ctx.GetCopyHandle(0));
    auto* mem = transfer.GetPointerUnsafe();
    size_t out_length = 0;
    if (mem && mem->GetOwner() && count && count <= 4096 && (count + 1) * sizeof(u64) <= mem->GetSize()) {
        auto& memory = mem->GetOwner()->GetMemory();
        const auto address = mem->GetSourceAddress();
        out_length = sizeof(u64) * (1 + count);
        memory.WriteBlock(address, &count, sizeof(count));
        for (size_t i = 0; i < count; ++i) {
            u64 id{}, length{};
            std::memcpy(&id, ids.data() + i * sizeof(id), sizeof(id));
            const FileSys::PatchManager pm{id, system.GetFileSystemController(), system.GetContentProvider()};
            const auto control = pm.GetControlMetadata();
            const auto size = control.second ? control.second->GetSize() : 0;
            if (size && size <= 2 * 1024 * 1024 && size <= mem->GetSize() - out_length) {
                auto bytes = control.second->ReadBytes(size);
                if (bytes.size() == size) {
                    SanitizeJPEGImageSize(bytes);
                    if (bytes.size() <= mem->GetSize() - out_length) {
                        length = bytes.size();
                        memory.WriteBlock(address + out_length, bytes.data(), length);
                        out_length += length;
                    }
                }
            }
            memory.WriteBlock(address + (i + 1) * sizeof(u64), &length, sizeof(length));
        }
    }
''' + s[b:]
ns.write_text(s)
edit(ns, '    const size_t total_data_size = app_count * title_entry_size;', '    const size_t total_data_size = t_mem && t_mem->GetOwner() && app_count <= t_mem->GetSize() / title_entry_size ? app_count * title_entry_size : 0;')
edit(ns, '''    if (t_mem != nullptr && app_count > 0) {
        auto& memory = system.ApplicationMemory();''','''    if (total_data_size) {
        auto& memory = t_mem->GetOwner()->GetMemory();''')
edit(ns, '            const u64 app_id = app_ids_buffer[i];', '''            u64 app_id{};
            std::memcpy(&app_id, app_ids_buffer.data() + i * sizeof(app_id), sizeof(app_id));''')
# Populate the host icon cache before a direct launch, using the title's control metadata.
edit(core, '            hk_library->AddEntriesFromContainer(file);', '''            if (hk_library->AddEntriesFromContainer(file)) {
                auto loader = Loader::GetLoader(*g_system, file);
                std::vector<u8> icon;
                if (loader && loader->ReadIcon(icon) == Loader::ResultStatus::Success && !icon.empty())
                    HKArtwork(path, icon.data(), icon.size());
            }''')
# Retain entry until the firmware has stopped and the surface is detached.
edit(session, '    private var scopedURL: URL?', '    var pendingTitle: GameEntry?\n    private var scopedURL: URL?')
edit(content, '        }, set: { _ in })) {', '''        }, set: { _ in }), onDismiss: {
            if let title = session.pendingTitle, session.phase == .idle {
                session.pendingTitle = nil
                session.start(title)
            }
        }) {''')

play.write_text((base / 'Play.swift').read_text() + '\n// MARK: - the surface' + play.read_text().split('// MARK: - the surface', 1)[1])
(app / 'Controls.swift').write_bytes((base / 'Controls.swift').read_bytes())
edit(root, '    HKConfigure(host, gameID)', '''    HKConfigure(host, gameID)
    SwitchBindings.configure(gameID.map { String(cString: $0) } ?? "home")''')
edit(pad, '                      userScale: CGFloat) -> [PlacedPadControl] {', '''                      userScale: CGFloat,
                      placements: [String:HKPlacement] = SwitchBindings.layout,
                      editing: Bool = false) -> [PlacedPadControl] {''')
edit(pad, '''        return specs.map { spec in
            let size = CGSize(width: spec.size.width * scale, height: spec.size.height * scale)''', '''        return specs.compactMap { spec -> PlacedPadControl? in
            let key = (bounds.width > bounds.height ? "w" : "p") + spec.identity
            let saved = placements[key] ?? HKPlacement()
            if saved.hidden && !editing { return nil }
            let factor = scale * min(1.8,max(0.55,saved.size))
            let size = CGSize(width:min(bounds.width,spec.size.width * factor),height:min(bounds.height,spec.size.height * factor))''')
edit(pad, '            // Keep the whole control on screen', '''            if let x = saved.x { centre.x = bounds.minX + bounds.width*x }
            if let y = saved.y { centre.y = bounds.minY + bounds.height*y }
            // Keep the whole control on screen''')
mixer = app / 'EdenInputMixer.swift'
edit(mixer, '        let combined = masks.reduce(UInt32(0)) { $0 | $1 }', '''        let combined = SwitchBindings.map(masks[EdenInputSource.hardware.rawValue],hardware:true)
            | SwitchBindings.map(masks[EdenInputSource.onScreen.rawValue],hardware:false)''')
edit(mixer, '        let chosen = hardware.isOffCentre ? hardware : onScreen', '''        let radius = hypot(hardware.x,hardware.y)
        let gain: Float = radius > SwitchBindings.dead ? min(1,(radius - SwitchBindings.dead)/(1 - SwitchBindings.dead))/radius : 0
        var chosen = gain > 0 ? StickValue(x:hardware.x*gain,y:hardware.y*gain) : onScreen
        if index == 1 && SwitchBindings.flip { chosen.y = -chosen.y }''')
edit(mixer,'eden_input_set_stick(UInt32(index),', 'eden_input_set_stick(UInt32(SwitchBindings.swap ? 1-index : index),')
hw = app / 'HardwareControllerInput.swift'
edit(hw, '    private var started = false', '''    private var started = false
    private var menuHeld = false
    private var interrupted = false
    func setInterrupted(_ value: Bool) {
        interrupted = value
        updateMotion()
    }
    func updateMotion() {
        if let motion = active?.motion {
            HKMotion(Unmanaged.passUnretained(motion).toOpaque(), SwitchBindings.motion && !interrupted && !HKMenuOpen() && HKPromptID() == 0)
        }
    }''')
edit(hw, '        active = controller', '        active = controller\n        updateMotion()')
edit(hw, '        active = nil', '''        if let motion = active?.motion { HKMotion(Unmanaged.passUnretained(motion).toOpaque(),false) }
        menuHeld = false
        active = nil''')
edit(hw, '        var mask: UInt32 = 0', '''        let chord = (pad.buttonMenu.isPressed && pad.buttonOptions?.isPressed == true) || pad.buttonHome?.isPressed == true
        let wasHeld = menuHeld
        menuHeld = chord
        if !interrupted && chord && !wasHeld { NotificationCenter.default.post(name:.hkQuick, object:nil) }
        if interrupted || chord || HKMenuOpen() || HKPromptID() != 0 {
            EdenInputMixer.shared.release(.hardware)
            return
        }
        var mask: UInt32 = 0''')
s = hw.read_text()
hw.write_text(s[:s.index('        // MOTION IS NOT FORWARDED')] + '    }\n}\n')
header.write_text(header.read_text()+'''void HKMotion(void *, bool);
bool HKMenuOpen(void);
''')
edit(bridge, 'static bool HKShouldPark(void) {', '''bool HKMenuOpen(void) { return atomic_load(&menuPaused); }
static bool HKShouldPark(void) {''')
s = bridge.read_text()
a = s.index('    case RETRO_ENVIRONMENT_GET_SENSOR_INTERFACE:')
b = s.index('    default:',a)
bridge.write_text(s[:a]+'''    case RETRO_ENVIRONMENT_GET_SENSOR_INTERFACE: {
        if (!data) return false;
        struct retro_sensor_interface *iface = data;
        iface->set_sensor_state = HKSensorState;
        iface->get_sensor_input = HKSensorInput;
        return true;
    }

'''+s[b:])
edit(bridge,'static bool EdenEnvironmentCB(unsigned cmd, void *data) {','''#import <GameController/GameController.h>
static _Atomic float hkSensors[6] = {0,0,1,0,0,0};
static bool HKSensorState(unsigned port, enum retro_sensor_action action, unsigned rate) {
    return port == 0 && action <= RETRO_SENSOR_GYROSCOPE_DISABLE;
}
static float HKSensorInput(unsigned port, unsigned id) {
    return port == 0 && id < 6 ? atomic_load(&hkSensors[id]) : 0;
}
void HKMotion(void *ptr, bool enabled) {
    GCMotion *motion = (__bridge GCMotion *)ptr;
    motion.valueChangedHandler = nil;
    for (int i=0; i<6; ++i) atomic_store(&hkSensors[i], i == 2 ? 1.f : 0.f);
    if (motion.sensorsRequireManualActivation) [motion setSensorsActive:enabled];
    if (!enabled) return;
    motion.valueChangedHandler = ^(GCMotion *m) {
        GCAcceleration a = m.acceleration;
        atomic_store(&hkSensors[0], (float)-a.x);
        atomic_store(&hkSensors[1], (float)-a.y);
        atomic_store(&hkSensors[2], (float)-a.z);
        if (m.hasRotationRate) {
            GCRotationRate r = m.rotationRate;
            atomic_store(&hkSensors[3], (float)r.x);
            atomic_store(&hkSensors[4], (float)r.y);
            atomic_store(&hkSensors[5], (float)r.z);
        }
    };
}
static bool EdenEnvironmentCB(unsigned cmd, void *data) {''')

# Respect game timing. Only QLaunch may opt out of the second vblank.
composer = Path('src/core/hle/service/nvnflinger/hardware_composer.cpp')
edit(composer,'#include <optional>','#include <optional>\n#include "common/settings.h"\nextern "C" bool HKHome60();')
edit(composer,'    if (swap_interval <= 0) {','''    if (swap_interval == 2 && HKHome60() && Settings::GetCurrentProgramID() == 0x0100000000001000ULL)
        return 1;
    if (swap_interval <= 0) {''')
settings = Path('src/common/settings.cpp')
edit(settings,'static u64 current_program_id = 0;', 'static std::atomic<u64> current_program_id{0};')
settings.write_text('#include <atomic>\n'+settings.read_text())
edit(content,'    @AppStorage("switch.home.library")','''    @AppStorage("switch.home.smooth") private var homeSmooth = true
    @AppStorage("switch.home.library")''')
edit(content,'                    Toggle("Show Hinoki games in HOME"', '''                    Toggle("Target 60 FPS in HOME", isOn: $homeSmooth)
                    Toggle("Show Hinoki games in HOME"''')
edit(bridge,'static _Atomic bool menuPaused;', '''static _Atomic bool homeSmooth, fullCapture;
bool HKHome60(void) { return atomic_load(&homeSmooth); }
bool HKFullCapture(void) { return atomic_load(&fullCapture); }
static _Atomic bool menuPaused;''')
edit(bridge,'    atomic_store(&menuPaused, false);','''    NSUserDefaults *opts = NSUserDefaults.standardUserDefaults;
    bool home = [[NSString stringWithUTF8String:rom_path] hasSuffix:@".applet"];
    atomic_store(&homeSmooth, home && (![opts objectForKey:@"switch.home.smooth"] || [opts boolForKey:@"switch.home.smooth"]));
    atomic_store(&fullCapture, home || [opts boolForKey:@"switch.capture.full"]);
    atomic_store(&menuPaused, false);''')
renderer = video/'renderer_vulkan/renderer_vulkan.cpp'
edit(renderer, 'extern "C" bool HKEnabled();','''extern "C" bool HKEnabled();
extern "C" bool HKFullCapture();
extern "C" bool HKCanPresent();''')
edit(renderer, '''    RenderAppletCaptureLayer(framebuffers);

    if (!render_window.IsShown()) {
        return;
    }''','''    if (!render_window.IsShown() || !HKCanPresent()) return;
    // The guest's LastFrame preview is separate from the displayed picture.
    // Keep full cadence for system software, never throttle screenshots.
    if (HKFullCapture() || capture_phase++ % 16 == 0)
        RenderAppletCaptureLayer(framebuffers);''')
edit(bridge,'bool HKMenuOpen(void) {', '''bool HKCanPresent(void) {
    return atomic_load(&g.visible) && atomic_load(&g.should_run) && !atomic_load(&menuPaused);
}
bool HKMenuOpen(void) {''')
edit(app/'SwitchOptions.swift', '    @AppStorage("eden_cache")','''    @AppStorage("switch.capture.full") private var capture = false
    @AppStorage("eden_cache")''')
edit(app/'SwitchOptions.swift', '            Toggle("Disk shader cache"', '''            Toggle("Full-rate applet previews", isOn: $capture)
            Text("Leave off to update system previews four times a second. Enable if an in-game applet shows an outdated image.").font(.caption)
            Toggle("Disk shader cache"''')

# Port zero shares touch, motion and the quick menu. Other pads get isolated snapshots.
header.write_text(header.read_text()+"""void HKPlayer(unsigned, bool, unsigned, float, float, float, float);
""")
edit(bridge, 'static void EdenInputPollCB(void) {', '''typedef struct {
    unsigned buttons;
    int16_t axes[2][2];
} HKPad;
static pthread_mutex_t hkPadsLock = PTHREAD_MUTEX_INITIALIZER;
static HKPad hkPads[4], hkSnapshots[4];
static atomic_uint hkConnected;
void HKPlayer(unsigned p, bool connected, unsigned mask, float x, float y, float rx, float ry) {
    if (!p || p >= 4) return;
    pthread_mutex_lock(&hkPadsLock);
    hkPads[p] = (HKPad){mask, {{x*32767,y*32767},{rx*32767,ry*32767}}};
    if (connected) atomic_fetch_or(&hkConnected, 1u<<p);
    else atomic_fetch_and(&hkConnected, ~(1u<<p));
    pthread_mutex_unlock(&hkPadsLock);
}
static unsigned HKSyncPlayers(unsigned previous) {
    unsigned now = atomic_load(&hkConnected);
    for (unsigned p=1; p<4; ++p) {
        if (previous == ~0u || ((now^previous) & (1u<<p)))
            retro_set_controller_port_device(p, (now & (1u<<p)) ? RETRO_DEVICE_JOYPAD : RETRO_DEVICE_NONE);
    }
    return now;
}
static void EdenInputPollCB(void) {
    if (atomic_load(&hkConnected)) {
        pthread_mutex_lock(&hkPadsLock);
        memcpy(hkSnapshots, hkPads, sizeof(hkPads));
        pthread_mutex_unlock(&hkPadsLock);
    } else {
        memset(hkSnapshots, 0, sizeof(hkSnapshots));
    }''')
edit(bridge, '        return 0;   // one player in cut one','''        if (port >= 4) return 0;
        const HKPad *pad = &hkSnapshots[port];
        if (device == RETRO_DEVICE_ANALOG && index < 2 && id < 2) return pad->axes[index][id];
        if (device == RETRO_DEVICE_JOYPAD) {
            if (id == RETRO_DEVICE_ID_JOYPAD_MASK) return (int16_t)pad->buttons;
            if (id < 16) return !!(pad->buttons & (1u << id));
        }
        return 0;''')
edit(bridge, '    retro_set_controller_port_device(0, RETRO_DEVICE_JOYPAD);','''    retro_set_controller_port_device(0, RETRO_DEVICE_JOYPAD);
    unsigned attachedPads = HKSyncPlayers(~0u);''')
edit(bridge, '        retro_run();','''        attachedPads = HKSyncPlayers(attachedPads);
        retro_run();''')
source = hw.read_text()
source = source[:source.index('/// ONE CONTROLLER')] + source[source.index('/// SDL3 IS NOT USED'):]
hw.write_text(source[:source.index('    private func handleConnect')] + '''    private var extra: [Int:GCController] = [:]
    var playerNames: [String] {
        (0..<4).compactMap { p in
            guard let controller = p == 0 ? active : extra[p] else { return nil }
            return "P\\(p+1) · " + (controller.vendorName ?? "Gamepad")
        }
    }
    func clearExtra() {
        for p in extra.keys { HKPlayer(UInt32(p), true, 0,0,0,0,0) }
    }
    private func handleConnect(_ controller: GCController?) {
        guard started, let controller, let pad = controller.extendedGamepad, controller !== active,
              !extra.values.contains(where: { $0 === controller }) else { return }
        guard active != nil else { attach(controller); return }
        guard let p = (1...3).first(where: { extra[$0] == nil }) else { return }
        extra[p] = controller
        controller.handlerQueue = .main
        controller.playerIndex = [GCControllerPlayerIndex.index1, .index2, .index3, .index4][p]
        pad.valueChangedHandler = { [weak self] gamepad, _ in
            guard let self, self.extra[p]?.extendedGamepad === gamepad else { return }
            self.publish(gamepad, port:p)
        }
        publish(pad, port:p)
    }
    private func removeExtra(_ p: Int) {
        extra.removeValue(forKey:p)?.extendedGamepad?.valueChangedHandler = nil
        HKPlayer(UInt32(p), false, 0,0,0,0,0)
    }
    private func handleDisconnect(_ controller: GCController?) {
        guard let controller else { return }
        let lostPrimary = controller === active
        if lostPrimary { detach() }
        if let p = extra.first(where: { $0.value === controller })?.key { removeExtra(p) }
        for c in GCController.controllers() where c !== controller { handleConnect(c) }
        // Leave multiplayer port assignments intact. Touch remains available to P1.
        if lostPrimary && active == nil && !HKMenuOpen() {
            NotificationCenter.default.post(name: .hkQuick, object: nil)
        }
    }
    private func adoptFirstAvailable() {
        for c in GCController.controllers() { handleConnect(c) }
    }

''' + source[source.index('    private func attach('):])
edit(hw,'        observers.removeAll()', '''        observers.removeAll()
        for p in Array(extra.keys) { removeExtra(p) }''')
edit(hw,'            self?.publish(gamepad)','''            guard let self, self.active?.extendedGamepad === gamepad else { return }
            self.publish(gamepad)''')
edit(hw,'private func publish(_ pad: GCExtendedGamepad) {','private func publish(_ pad: GCExtendedGamepad, port: Int = 0) {')
edit(hw,'let chord = (pad.buttonMenu','let chord = port == 0 && ((pad.buttonMenu')
edit(hw,'pad.buttonHome?.isPressed == true','pad.buttonHome?.isPressed == true)')
edit(hw,'        menuHeld = chord','        if port == 0 { menuHeld = chord }')
edit(hw,'            EdenInputMixer.shared.release(.hardware)','''            if port == 0 { EdenInputMixer.shared.release(.hardware) }
            else { HKPlayer(UInt32(port), true, 0,0,0,0,0) }''')
edit(hw,'        EdenInputMixer.shared.setButtons(mask, from: .hardware)','''        if port > 0 {
            func filtered(_ stick: GCControllerDirectionPad, _ flip: Bool) -> (Float, Float) {
                let x = stick.xAxis.value, y = stick.yAxis.value
                let r = hypot(x,y), d = SwitchBindings.dead
                guard r > d else { return (0,0) }
                let scale = min(1,(r-d)/(1-d))/r
                return (x*scale, (flip ? y : -y)*scale)
            }
            var l = filtered(pad.leftThumbstick,false)
            var r = filtered(pad.rightThumbstick,SwitchBindings.flip)
            if SwitchBindings.swap { swap(&l,&r) }
            HKPlayer(UInt32(port),true,SwitchBindings.map(mask,hardware:true),l.0,l.1,r.0,r.1)
            return
        }
        EdenInputMixer.shared.setButtons(mask, from: .hardware)''')
# Use the LiveArea identity for launches from both the library and the HOME menu.
header.write_text(header.read_text() + 'void HKLoadProfile(const char *);\n')
edit(library,'import Foundation','import Foundation\nimport CryptoKit')
edit(library,'    var name: String { url.deletingPathExtension().lastPathComponent }',r'''    var profileID: String {
        if url.pathExtension == "applet" { return "home" }
        let identity = url.path.hasPrefix(EdenPaths.dataRoot.path + "/") ? url.lastPathComponent : url.path
        return "NX" + SHA256.hash(data: Data(identity.utf8)).prefix(10).map { String(format: "%02x", $0) }.joined()
    }
    var name: String {
        let base = url.deletingPathExtension().lastPathComponent
        let clean = base.replacingOccurrences(of: #"\s*\[[^\]]*\]"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return UserDefaults.standard.string(forKey: "eden.title." + profileID) ?? (clean.isEmpty ? base : clean)
    }
    var artwork: String {
        let icons = EdenPaths.dataRoot.appendingPathComponent("icons")
        for filename in [profileID + ".png", url.deletingPathExtension().lastPathComponent + ".png"] {
            let path = icons.appendingPathComponent(filename).path
            if FileManager.default.fileExists(atPath:path) { return path }
        }
        return icons.appendingPathComponent(url.lastPathComponent + ".jpg").path
    }''')
edit(session,'        currentGame = game','''        let profileID = game.profileID
        profileID.withCString { HKLoadProfile($0) }
        SwitchBindings.configure(profileID)
        currentGame = game''')

# Select the compatibility path from the actual program ID before the GPU
# caches its accuracy. The next load reapplies the user's settings.
header.write_text(header.read_text() + 'bool HKHighRequired(void);\n')
edit(core, 'extern "C" void HKPumpPrompt();', '''extern "C" bool HKHighRequired() {
    return Settings::GetCurrentProgramID() == 0x0100EA80032EA000ULL;
}
extern "C" void HKPumpPrompt();''')
engine = Path('src/core/core.cpp')
edit(engine, '        Settings::SetCurrentProgramID(params.program_id);', '''        Settings::SetCurrentProgramID(params.program_id);
        if (params.program_id == 0x0100EA80032EA000ULL) {
            Settings::values.gpu_accuracy.SetValue(Settings::GpuAccuracy::High);
            Settings::values.use_reactive_flushing.SetValue(true);
            LOG_WARNING(Core, "NSMBU Deluxe: using high GPU accuracy");
        }''')

# Direct launches lacked the control record seen by the child NCA loader
# and NS services. Reuse the parsed container, never install or copy it.
edit(core,'static std::unique_ptr<FileSys::ManualContentProvider> hk_library;', '''static std::unique_ptr<FileSys::ManualContentProvider> hk_library;
static thread_local bool hk_loading_game = false;
void HKAttachControl(Core::System& system, u64 id, FileSys::VirtualFile file) {
    if (!hk_loading_game || !id || !file || hk_library ||
        system.GetContentProvider().HasEntry(id, FileSys::ContentRecordType::Control)) return;
    hk_library = std::make_unique<FileSys::ManualContentProvider>();
    hk_library->AddEntry(FileSys::TitleType::Application, FileSys::ContentRecordType::Control, id, file);
    system.RegisterContentProvider(FileSys::ContentProviderUnionSlot::FrontendManual, hk_library.get());
}''')
edit(core,'    const Core::SystemResultStatus result = g_system->Load(*g_emu_window, target, params);','''    hk_loading_game = params.applet_id == Service::AM::AppletId::Application;
    const Core::SystemResultStatus result = g_system->Load(*g_emu_window, target, params);
    hk_loading_game = false;''')
loader_dir = Path('src/core/loader')
nsp_file = loader_dir/'nsp.cpp'
xci_file = loader_dir/'xci.cpp'
for source in [nsp_file, xci_file]:
    edit(source, 'namespace Loader {','''void HKAttachControl(Core::System&, u64, FileSys::VirtualFile);
namespace Loader {''')
edit(nsp_file, '''        secondary_loader = std::make_unique<AppLoader_NCA>(
            nsp->GetNCAFile(nsp->GetProgramTitleID(), FileSys::ContentRecordType::Program));''','')
edit(nsp_file, '        const auto control_nca =','''        const auto program = nsp->GetNCAFile(nsp->GetProgramTitleID(), FileSys::ContentRecordType::Program);
        if (!program) return;
        secondary_loader = std::make_unique<AppLoader_NCA>(program);
        const auto control_nca =''')
edit(nsp_file, '    const auto result = secondary_loader->Load(process, system);','''    if (!secondary_loader) return {ResultStatus::ErrorNSPMissingProgramNCA, {}};
    if (nacp_file && !nsp->IsExtractedType()) {
        HKAttachControl(system, title_id,
            nsp->GetNCAFile(FileSys::GetBaseTitleID(title_id), FileSys::ContentRecordType::Control));
    }
    const auto result = secondary_loader->Load(process, system);''')
edit(xci_file, '    const auto result = nca_loader->Load(process, system);','''    if (nacp_file) {
        HKAttachControl(system, xci->GetProgramTitleID(), xci->GetNCAFileByType(FileSys::NCAContentType::Control));
    }
    const auto result = nca_loader->Load(process, system);''')

# A guest can request exit itself. Run the same join and cleanup as Stop
# before entering .stopping, since stop() ignores a second request.
edit(session, '''        case EdenBridgeStateStopping:
            phase = .stopping''','''        case EdenBridgeStateStopping:
            stop()
            return''')

# Preserve the Switch memory layout. Avoid faulting every blank 16 KiB
# host page into RAM when an application reserves a large heap.
header.write_text(header.read_text() + 'bool HKCompact(void);\nunsigned long long HKLoan(void);\n')
memory = Path('src/common/host_memory.cpp')
(memory.parent/'hinoki_sparse.h').write_bytes((base/'Sparse.h').read_bytes())
edit(memory, '#define EDEN_IOS_NO_FASTMEM 1', '''#define EDEN_IOS_NO_FASTMEM 1
#include "hinoki_sparse.h"
#include <unistd.h>
extern "C" bool HKStartLoan(void*, size_t);
extern "C" void HKFinishLoan();
extern "C" unsigned long long HKLoan();
extern "C" bool HKFreshPages(void*, size_t);
extern "C" void HKClearLent(void*, size_t);''')
edit(memory, '        void* const backing = mmap(nullptr, backing_size, PROT_READ | PROT_WRITE,\n                                   MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);', '''        void* backing = mmap(nullptr, backing_size, PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (backing != MAP_FAILED && !HKStartLoan(backing, backing_size)) {
            munmap(backing, backing_size);
            HKFinishLoan();
            backing = mmap(nullptr, backing_size, PROT_READ | PROT_WRITE,
                           MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        }''')
edit(memory, '''    if (fallback_buffer) {
        munmap(backing_base, backing_size);
    }''','''    if (fallback_buffer) {
        munmap(backing_base, backing_size);
#ifdef EDEN_IOS_NO_FASTMEM
        HKFinishLoan();
#endif
    }''')
edit(memory,'    std::memset(backing_base + physical_offset, fill_value, length);','''#ifdef EDEN_IOS_NO_FASTMEM
    if (!backing_base || physical_offset > backing_size || length > backing_size - physical_offset) {
        LOG_ERROR(HW_Memory, "Ignoring invalid guest RAM clear");
        return;
    }
    static const size_t page = static_cast<size_t>(getpagesize());
    Hinoki::Clear(backing_base, physical_offset, length, fill_value, 832ULL << 20, HKLoan(), page, HKFreshPages, HKClearLent);
#else
    std::memset(backing_base + physical_offset, fill_value, length);
#endif''')
manager = Path('src/core/hle/kernel/k_memory_manager.cpp')
code = manager.read_text()
i = code.index('    // Process.\n    while (offset <= last)', code.index('bool KMemoryManager::Impl::ProcessOptimizedAllocation'))
j = code.index('    // Return the number',i)
code = code[:i]+'''    // Coalesce only consecutive NEW guest pages. Never touch a previously
    // optimized page, even if it shares a host page with a new one.
    const auto fresh = [&](size_t n) {
        constexpr auto bits = Common::BitSize<u64>();
        return !(optimize_map[n / bits] & (u64(1) << (n % bits)));
    };
    const auto start = offset;
    while (offset <= last) {
        if (!fresh(offset)) {
            ++offset;
            continue;
        }
        const auto first = offset++;
        while (offset <= last && fresh(offset)) ++offset;
        any_new = true;
        device_memory.buffer.ClearBackingRegion(
            GetInteger(block) - Core::DramMemoryMap::Base + (first - start) * PageSize,
            (offset - first) * PageSize, fill_pattern);
    }

'''+code[j:]
manager.write_text(code)
stage = video/'renderer_vulkan/vk_staging_buffer_pool.cpp'
edit(stage, 'size_t GetStreamBufferSize(const Device& device) {', '''extern "C" bool HKCompact();
size_t GetStreamBufferSize(const Device& device) {
    if (device.IsMoltenVK()) return HKCompact() ? 32_MiB : 64_MiB;''')
tex = video/'texture_cache/texture_cache.h'
buf = video/'buffer_cache/buffer_cache.h'
for cache in [tex, buf]:
    edit(cache, '#pragma once', '#pragma once\nextern "C" bool HKCompact();')
edit(tex, '        minimum_memory = 0;\n    }', '''        minimum_memory = 0;\n    }\n    // Unified memory is also used by guest RAM, code, and the OS.
    minimum_memory = (HKCompact() ? 128ULL : 256ULL) << 20;
    expected_memory = (HKCompact() ? 384ULL : 640ULL) << 20;
    critical_memory = (HKCompact() ? 704ULL : 1024ULL) << 20;

''')
edit(buf, '    if (!runtime.CanReportMemoryUsage()) {','''    if (HKCompact()) {
        minimum_memory = 192ULL << 20;
        critical_memory = 512ULL << 20;
        return;
    }
    if (!runtime.CanReportMemoryUsage()) {''')
for cache in [tex,buf]:
    cache.write_text(cache.read_text().replace('lru_cache.ForEachItemBelow(frame_tick - ticks_to_destroy,', 'if (frame_tick >= ticks_to_destroy) lru_cache.ForEachItemBelow(frame_tick - ticks_to_destroy,'))

# Use the existing session poll. Do not attribute time to the boot screen,
# background, quick menu or an applet. Flush on stop, failure and every 30s.
edit(session, '    private func endPolling() {', '''    private var playKey: String?
    private var playTick: TimeInterval?
    private var pendingSeconds: TimeInterval = 0

    private func savePlayTime() {
        guard let key = playKey, pendingSeconds > 0 else { return }
        let prefs = UserDefaults.standard
        prefs.set(prefs.double(forKey: key) + pendingSeconds, forKey: key)
        pendingSeconds = 0
    }

    private func samplePlayTime() {
        guard playKey != nil, UIApplication.shared.applicationState == .active,
              !HKMenuOpen(), HKPromptID() == 0 else {
            if playTick != nil { savePlayTime() }
            playTick = nil
            return
        }
        let now = ProcessInfo.processInfo.systemUptime
        if let last = playTick, now >= last, now - last < 2 {
            pendingSeconds += now - last
            if pendingSeconds >= 30 { savePlayTime() }
        }
        playTick = now
    }

    private func endPolling() {
        savePlayTime()
        playKey = nil
        playTick = nil''')
edit(session, '''            if phase != .running, let file = currentGame?.url.lastPathComponent {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "eden.last." + file)
            }''','''            if phase != .running, let game = currentGame {
                let id = game.profileID
                if id != "home" {
                    UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "eden.recent." + id)
                    playKey = "eden.seconds." + id
                }
            }
            samplePlayTime()''')
# ---- Speed: thread priorities ----
# Upstream gives iOS threads a raw scheduler priority. That takes them out of the quality of service
# classes, and the pipeline builders (priority Low) ended up with background work on the slow cores
# while the game's picture waited for them. Every new effect was a long stall.
thread = Path("src/common/thread.cpp")
edit(thread, """#elif defined(__linux__)
    const int nice_value = NiceValueForPriority(new_priority);
    if (setpriority(PRIO_PROCESS, 0, nice_value) != 0) {""", """#elif defined(__APPLE__)
    const qos_class_t wanted = new_priority == ThreadPriority::Low      ? QOS_CLASS_UTILITY
                               : new_priority == ThreadPriority::Normal ? QOS_CLASS_USER_INITIATED
                                                                        : QOS_CLASS_USER_INTERACTIVE;
    pthread_set_qos_class_self_np(wanted, 0);
#elif defined(__linux__)
    const int nice_value = NiceValueForPriority(new_priority);
    if (setpriority(PRIO_PROCESS, 0, nice_value) != 0) {""")
edit(thread, "#include <mach/mach.h>", "#include <mach/mach.h>\n#include <pthread.h>\n#include <pthread/qos.h>")
edit(Path("src/common/thread_worker.h"), """            if (placement != ThreadPlacement::Default) {
                Common::SetCurrentThreadPriority(ThreadPriority::Low);
            }""", """            if (thread_name == "VkPipelineBuilder") {
                Common::SetCurrentThreadPriority(ThreadPriority::Normal); // the picture waits for it
            } else if (placement != ThreadPlacement::Default) {
                Common::SetCurrentThreadPriority(ThreadPriority::Low);
            }""")

# The desktop's automatic anisotropic filtering is not for a phone: what the game asks for is used
edit(core, '    Settings::values.accelerate_astc.SetValue(', '    Settings::values.max_anisotropy.SetValue(Settings::AnisotropyMode::Default);\n    Settings::values.accelerate_astc.SetValue(')

# ---- Memory: what the caches count ----
# MoltenVK's answer to "how much memory is in use" is everything Metal has allocated: buffers, the
# screen, shaders. Compared with a budget for textures alone, a big game was always over it: every
# frame textures that had rested for 10 frames were thrown out (with a full wait for the GPU for each
# one the game had drawn) and loaded again a moment later. Each cache counts its own now, and lets
# go sooner when iOS is about to run out.
for cache in [tex, buf]:
    edit(cache, """    if (runtime.CanReportMemoryUsage()) {
        total_used_memory = runtime.GetDeviceMemoryUsage();
    }
""", """    HKTuneBudget();
""")
    edit(cache, 'extern "C" bool HKCompact();', 'extern "C" bool HKCompact();\nextern "C" int HKPressure();')
edit(tex, """template <class P>
void TextureCache<P>::TickFrame() {""", """template <class P>
void TextureCache<P>::HKTuneBudget() {
    const int pressure = HKPressure();
    const bool compact = HKCompact();
    minimum_memory = (pressure ? 96ULL : compact ? 128ULL : 256ULL) << 20;
    expected_memory = (pressure == 2 ? 160ULL : pressure ? 288ULL : compact ? 384ULL : 576ULL) << 20;
    critical_memory = (pressure == 2 ? 288ULL : pressure ? 448ULL : compact ? 640ULL : 960ULL) << 20;
    if (frame_tick % 300 == 299 && (frame_tick < 1800 || frame_tick % 900 == 899)) {
        LOG_WARNING(Render_Vulkan,
                    "Hinoki memory: app {} MiB, {} MiB left, {} MiB lent by helpers; textures {} MiB, "
                    "Metal in all {} MiB{}",
                    HKFootprint() >> 20, HKLeft() >> 20, HKLoan() >> 20, total_used_memory >> 20,
                    runtime.CanReportMemoryUsage() ? runtime.GetDeviceMemoryUsage() >> 20 : 0,
                    pressure ? ", low" : "");
        LOG_WARNING(Render_Vulkan,
                    "Hinoki speed: {}; shaders: {} built in the background, {} waited for, {} draws left out",
                    HKReport(frame_tick), Common::hk_built_behind.load(), Common::hk_built_waiting.load(),
                    Common::hk_left_out.load());
    }
}

template <class P>
void TextureCache<P>::TickFrame() {""")
edit(tex, 'extern "C" int HKPressure();', 'extern "C" int HKPressure();\nextern "C" unsigned long long HKFootprint();\nextern "C" unsigned long long HKLeft();\nextern "C" unsigned long long HKLoan();\nextern "C" const char* HKReport(unsigned long long);\n#include "common/hinoki_stats.h"')
edit(tex, "        ticks_to_destroy = aggressive_mode ? 10ULL : high_priority_mode ? 25ULL : 50ULL;",
     """        ticks_to_destroy = aggressive_mode      ? (HKPressure() == 2 ? 10ULL : 30ULL)
                           : high_priority_mode ? 90ULL
                           : HKPressure()       ? 240ULL
                                                : 3600ULL;""")
# There is room: a texture may rest for a minute (it was 4 seconds, so each part of a track loaded its
# textures again every lap). And a picture the GPU drew that can't be saved is not thrown away: it
# came back empty.
edit(tex, "        const bool must_download = IsDownloadable(image) && False(image.flags & ImageFlagBits::BadOverlap);\n",
     """        const bool must_download = IsDownloadable(image) && False(image.flags & ImageFlagBits::BadOverlap);
        if (!must_download && True(image.flags & ImageFlagBits::GpuModified) && HKPressure() < 2) {
            return false;
        }
""")
# Saving a picture the game drew means a full wait for the GPU: a few in one frame is a visible stall
edit(tex, """        if (must_download) {
            auto map = runtime.DownloadStagingBuffer(image.unswizzled_size_bytes);""", """        if (must_download && HKPressure() < 2 && ++hk_downloads > 1) {
            return false;
        }
        if (must_download) {
            auto map = runtime.DownloadStagingBuffer(image.unswizzled_size_bytes);""")
edit(tex, "    const auto Cleanup = [this, &num_iterations, &high_priority_mode, &aggressive_mode](ImageId image_id) {",
     "    int hk_downloads = 0;\n    const auto Cleanup = [this, &num_iterations, &high_priority_mode, &aggressive_mode, &hk_downloads](ImageId image_id) {")
edit(Path("src/video_core/texture_cache/texture_cache_base.h"), "    void TickFrame();", "    void TickFrame();\n    void HKTuneBudget();")
edit(buf, """template <class P>
void BufferCache<P>::TickFrame() {""", """template <class P>
void BufferCache<P>::HKTuneBudget() {
    const int pressure = HKPressure();
    const bool compact = HKCompact();
    minimum_memory = (pressure ? 96ULL : compact ? 192ULL : 384ULL) << 20;
    critical_memory = (pressure == 2 ? 192ULL : pressure ? 320ULL : compact ? 512ULL : 768ULL) << 20;
}

template <class P>
void BufferCache<P>::TickFrame() {""")
edit(Path("src/video_core/buffer_cache/buffer_cache_base.h"), "    void TickFrame();", "    void TickFrame();\n    void HKTuneBudget();")

# ---- Memory: MoltenVK keeps the source text of every shader for the whole session ----
# Compressed, and more than one shader at a time may be compiled. MoltenVK reads these once, when it
# is first used; they are taken back afterwards, since the other systems' MoltenVK reads the same names.
library = Path("src/video_core/vulkan_common/vulkan_library.cpp")
edit(library, """    bool opened = false;
    for (const auto& library_path : library_paths) {""", """    bool opened = false;
    setenv("MVK_CONFIG_SHADER_COMPRESSION_ALGORITHM", "3", 0); // LZ4
    setenv("MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION", "1", 0);
    // The Metal commands are made on MoltenVK's own thread, while the next ones are recorded, and a
    // GPU error costs a frame, not the session
    setenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS", "0", 0);
    setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 0);
    for (const auto& library_path : library_paths) {""")
edit(library, "#include <string>", "#include <cstdlib>\n#include <string>")
edit(Path("src/video_core/renderer_vulkan/renderer_vulkan.cpp"), """    const vk::PhysicalDevice physical_device(devices[device_index], dld);
""", """#if defined(__APPLE__)
    unsetenv("MVK_CONFIG_SHADER_COMPRESSION_ALGORITHM");
    unsetenv("MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION");
    unsetenv("MVK_CONFIG_SYNCHRONOUS_QUEUE_SUBMITS");
    unsetenv("MVK_CONFIG_RESUME_LOST_DEVICE");
#endif
    const vk::PhysicalDevice physical_device(devices[device_index], dld);
""")

# ---- CPU: the ARM64 recompiler ----
# 1. When the code cache was full and was emptied in the middle of a run, the return stack still held
#    addresses in it: the next return jumped into whatever was compiled there since (a crash after a
#    long session). 2. Every indirect jump (virtual calls, function pointers) left the compiled code
#    for a hash lookup in C++; a table of recent targets answers most of them now. 3. Loads may read
#    memory that the GPU cache watches directly when nobody wants to know about reads.
arm = Path("src/dynarmic/src/dynarmic/backend/arm64")
edit(arm/"address_space.h", """    std::size_t GetRemainingSize();
""", """public:
    // Hinoki: recent targets of indirect jumps, looked up by the dispatcher's own code
    struct FastEntry {
        u64 location;
        CodePtr entry_point;
    };
    static_assert(sizeof(FastEntry) == 16);
    static constexpr std::size_t FastBits = 14;
    static constexpr std::size_t FastIndex(u64 location) {
        return ((location >> 2) ^ (location >> 16)) & ((std::size_t{1} << FastBits) - 1);
    }

protected:
    /// For the dispatcher: the block at this location. When making it emptied the code cache, the
    /// addresses in the return stack are gone too.
    template <typename Stack>
    CodePtr Dispatch(IR::LocationDescriptor descriptor, Stack& stack) {
        const std::size_t before = clear_count;
        const CodePtr entry_point = GetOrEmit(descriptor);
        if (before != clear_count) {
            for (auto& entry : stack.rsb) {
                entry.code_ptr = std::bit_cast<u64>(prelude_info.return_to_dispatcher);
            }
        }
        if (fast_table) {
            fast_table[FastIndex(descriptor.Value())] = {descriptor.Value(), entry_point};
        }
        return entry_point;
    }
    std::unique_ptr<FastEntry[]> fast_table;
    std::size_t clear_count = 0;

    std::size_t GetRemainingSize();
""")
edit(arm/"address_space.h", "#pragma once\n", "#pragma once\n\n#include <bit>\n#include <memory>\n")
edit(arm/"address_space.cpp", """        block_entries.erase(iter);
""", """        block_entries.erase(iter);
        if (fast_table) {
            auto& fast = fast_table[FastIndex(descriptor.Value())];
            if (fast.location == descriptor.Value()) {
                fast = {~u64{0}, nullptr};
            }
        }
""")
edit(arm/"address_space.cpp", """void AddressSpace::ClearCache() {
""", """void AddressSpace::ClearCache() {
    ++clear_count;
    if (fast_table) {
        std::fill_n(fast_table.get(), std::size_t{1} << FastBits, FastEntry{~u64{0}, nullptr});
    }
""")
edit(arm/"address_space.cpp", "#include <bit>\n", "#include <algorithm>\n#include <bit>\n")
# (the links of a block to the shared code are never needed again, and there are tens of thousands)
edit(arm/"address_space.cpp", """    ASSERT(block_infos.insert({block_info.entry_point, block_info}).second);
""", """    {
        EmittedBlockInfo kept = block_info;
        kept.relocations = {};
        ASSERT(block_infos.insert({block_info.entry_point, std::move(kept)}).second);
    }
""")
for bits in ["32", "64"]:
    space = arm/f"a{bits}_address_space.cpp"
    edit(space, f"""        const auto fn = [](A{bits}AddressSpace& self, A{bits}JitState& context) -> CodePtr {{
            return self.GetOrEmit(context.GetLocationDescriptor());
        }};""", f"""        const auto fn = [](A{bits}AddressSpace& self, A{bits}JitState& context, StackLayout& stack) -> CodePtr {{
            return self.Dispatch(context.GetLocationDescriptor(), stack);
        }};""")
    edit(space, """        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.LDR(Xscratch0, l_addr);
        code.BLR(Xscratch0);
        code.BR(X0);
""", """HK_FAST        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.MOV(X2, SP);
        code.LDR(Xscratch0, l_addr);
        code.BLR(Xscratch0);
        code.BR(X0);
""".replace("HK_FAST", """        // The same value as A64JitState::GetLocationDescriptor, then FastIndex of it
        oaknut::Label l_slow, l_table;
        code.LDR(W0, Xstate, offsetof(A64JitState, fpcr));
        code.LDR(X1, Xstate, offsetof(A64JitState, pc));
        code.MOV(W2, A64::LocationDescriptor::fpcr_mask);
        code.AND(W0, W0, W2);
        code.AND(X1, X1, A64::LocationDescriptor::pc_mask);
        code.LSL(X0, X0, A64::LocationDescriptor::fpcr_shift);
        code.ORR(X0, X0, X1);
        code.UBFX(X2, X0, 2, FastBits);
        code.UBFX(X3, X0, 16, FastBits);
        code.EOR(X2, X2, X3);
        code.LDR(X3, l_table);
        code.ADD(X2, X3, X2, LSL, 4);
        code.LDP(X4, X5, X2);
        code.CMP(X4, X0);
        code.B(NE, l_slow);
        code.BR(X5);
        code.l(l_slow);
""" if bits == "64" else ""))
edit(arm/"a64_address_space.cpp", """        code.l(l_addr);
        code.dx(std::bit_cast<u64>(Common::FptrCast(fn)));
""", """        code.l(l_addr);
        code.dx(std::bit_cast<u64>(Common::FptrCast(fn)));
        code.l(l_table);
        code.dx(std::bit_cast<u64>(fast_table.get()));
""")
edit(arm/"a64_address_space.cpp", """    using namespace oaknut::util;

    UnprotectCodeMemory();

    prelude_info.read_memory_8 =""", """    using namespace oaknut::util;

    fast_table = std::make_unique<FastEntry[]>(std::size_t{1} << FastBits);
    std::fill_n(fast_table.get(), std::size_t{1} << FastBits, FastEntry{~u64{0}, nullptr});

    UnprotectCodeMemory();

    prelude_info.read_memory_8 =""")
for bits in ["32", "64"]:
    edit(Path(f"src/dynarmic/src/dynarmic/interface/A{bits}/config.h"),
         "    std::optional<std::uint8_t> page_table_marked_bit = std::nullopt;\n",
         "    std::optional<std::uint8_t> page_table_marked_bit = std::nullopt;\n\n"
         "    /// Hinoki: only stores fall back on a marked page, loads read it like any other.\n"
         "    bool page_table_marked_reads_direct = false;\n")
    edit(arm/f"a{bits}_address_space.cpp",
         "        .page_table_marked_bit = conf.page_table_marked_bit,\n",
         "        .page_table_marked_bit = conf.page_table_marked_bit,\n"
         "        .page_table_marked_reads_direct = conf.page_table_marked_reads_direct,\n")
edit(arm/"emit_arm64.h", "    std::optional<std::uint8_t> page_table_marked_bit;\n",
     "    std::optional<std::uint8_t> page_table_marked_bit;\n    bool page_table_marked_reads_direct;\n")
mem64 = arm/"emit_arm64_memory.cpp"
edit(mem64, "InlinePageTableEmitVAddrLookup(oaknut::CodeGenerator& code, EmitContext& ctx, oaknut::XReg Xaddr, const SharedLabel& fallback) {",
     "InlinePageTableEmitVAddrLookup(oaknut::CodeGenerator& code, EmitContext& ctx, oaknut::XReg Xaddr, const SharedLabel& fallback, bool load) {")
edit(mem64, "    if (ctx.conf.page_table_marked_bit) {", "    if (ctx.conf.page_table_marked_bit && !(load && ctx.conf.page_table_marked_reads_direct)) {")
text = mem64.read_text()
call = "InlinePageTableEmitVAddrLookup<bitsize>(code, ctx, Xaddr, fallback);\n    EmitMemory"
assert text.count(call + "Ldr") == 1 and text.count(call + "Str") == 1
text = text.replace(call + "Ldr", call.replace("fallback);", "fallback, true);") + "Ldr")
text = text.replace(call + "Str", call.replace("fallback);", "fallback, false);") + "Str")
mem64.write_text(text)

# ---- CPU: reads of memory the GPU cache watches ----
# With fastmem (Android) such a read goes straight to memory unless reactive flushing is on: only
# writes are caught. iOS has no fastmem (16 KiB pages), and the page table caught both. Every load
# from a page with a vertex buffer or texture in it left the compiled code, took the texture cache's
# lock (the GPU thread holds it while it draws) and could wait for a whole GPU flush.
for bits in ["32", "64"]:
    edit(Path(f"src/core/arm/dynarmic/arm_dynarmic_{bits}.cpp"), "        config.page_table_marked_bit = 0;\n",
         "        config.page_table_marked_bit = 0;\n"
         "        config.page_table_marked_reads_direct =\n"
         "            !Settings::values.use_reactive_flushing.GetValue() && !m_system.DebuggerEnabled();\n")
memory = Path("src/core/memory.cpp")
edit(memory, """        }, [&]() {
            HandleRasterizerDownload(addr, sizeof(T));
        }); ptr) [[likely]] {""", """        }, [&]() {
            // (the loads the compiled code hands on, across the end of a page, are no different)
            if (Settings::values.use_reactive_flushing.GetValue()) {
                HandleRasterizerDownload(addr, sizeof(T));
            }
        }); ptr) [[likely]] {""")
# Writes to such pages are remembered per page, so they don't take the locks every time. One page per
# core was remembered; games write to several in turn. (What is remembered only says that the write
# is collected and handed to the GPU thread, which every write is.)
edit(memory, """            auto& current_area = rasterizer_write_areas[core];
            PAddr subaddress = address >> YUZU_PAGEBITS;""", """            PAddr subaddress = address >> YUZU_PAGEBITS;
            auto& current_area = rasterizer_write_areas[core][subaddress % HKWriteAreas];""")
edit(memory, "    std::array<GPUDirtyState, Core::Hardware::NUM_CPU_CORES> rasterizer_write_areas{};",
     """    static constexpr size_t HKWriteAreas = 32;
    std::array<std::array<GPUDirtyState, HKWriteAreas>, Core::Hardware::NUM_CPU_CORES> rasterizer_write_areas{};""")
# An empty texture descriptor (Mario Kart 8 has some) is no news: it was logged and flushed to disk
# in the middle of a race
edit(Path("src/video_core/texture_cache/format_lookup_table.cpp"), """    UNIMPLEMENTED_MSG("texture format={} srgb""", """    if (static_cast<int>(format) == 0) {
        return PixelFormat::A8B8G8R8_UNORM;
    }
    UNIMPLEMENTED_MSG("texture format={} srgb""")

# ---- CPU: the recompiler's notes about its blocks ----
# Per block and core: a set, a map of vectors, two tree nodes and an interval map, 24 times the size
# of the game's code in tiny allocations (hundreds of MB in a big game, minutes of malloc over a
# session, and seconds to give back at the end). Now flat lists; what only fastmem needs is only
# kept with fastmem (there is none on iOS).
ranges_h = Path("src/dynarmic/src/dynarmic/backend/block_range_information.h")
edit(ranges_h, "    boost::icl::interval_map<P, ::Common::unordered_set<IR::LocationDescriptor>> block_ranges;\n",
     """    // By 4 KiB page of the guest's code; a block across pages is in each of them
    struct Entry {
        P first;
        P last;
        u64 location;
    };
    static constexpr int PageBits = 12;
    ::Common::unordered_map<P, std::vector<Entry>> pages;
""")
edit(ranges_h, "#include <set>\n", "#include <set>\n#include <vector>\n")
ranges = Path("src/dynarmic/src/dynarmic/backend/block_range_information.cpp")
edit(ranges, "    block_ranges.add(std::make_pair(range, ::Common::unordered_set<IR::LocationDescriptor>{location}));\n",
     """    if (boost::icl::is_empty(range)) {
        return;
    }
    const P first = boost::icl::first(range), last = boost::icl::last(range);
    for (P page = first >> PageBits;; ++page) {
        pages[page].push_back({first, last, location.Value()});
        if (page == last >> PageBits) {
            break;
        }
    }
""")
edit(ranges, "    block_ranges.clear();\n", "    pages.clear();\n")
edit(ranges, """        auto pair = block_ranges.equal_range(invalidate_interval);
        for (auto it = pair.first; it != pair.second; ++it)
            for (const auto& descriptor : it->second)
                erase_locations.insert(descriptor);
    }
    // TODO: EFFICIENCY: Remove ranges that are to be erased.
""", """        if (boost::icl::is_empty(invalidate_interval)) {
            continue;
        }
        const P first = boost::icl::first(invalidate_interval), last = boost::icl::last(invalidate_interval);
        const auto take = [&](std::vector<Entry>& list) {
            std::erase_if(list, [&](const Entry& entry) {
                if (entry.last < first || entry.first > last) {
                    return false;
                }
                erase_locations.insert(IR::LocationDescriptor{entry.location});
                return true;
            });
        };
        const P first_page = first >> PageBits, last_page = last >> PageBits;
        if (last_page - first_page >= pages.size()) {
            for (auto& [page, list] : pages) {
                take(list);
            }
        } else {
            for (P page = first_page;; ++page) {
                if (const auto it = pages.find(page); it != pages.end()) {
                    take(it->second);
                }
                if (page == last_page) {
                    break;
                }
            }
        }
    }
""")
space_h = arm/"address_space.h"
space = arm/"address_space.cpp"
edit(space_h, "    ::Common::unordered_map<IR::LocationDescriptor, ::Common::unordered_set<CodePtr>> block_references;\n",
     """    // Every place that jumps to a block (made or not yet made): a list per target through one array
    struct LinkSite {
        u32 place; // offset in the code memory / 4, and the kind of jump in the top bit
        u32 next;
    };
    static constexpr u32 NoSite = ~u32{0};
    std::vector<LinkSite> link_sites;
    ::Common::unordered_map<IR::LocationDescriptor, u32> link_heads;
""")
edit(space_h, "#include <memory>\n", "#include <memory>\n#include <vector>\n")
edit(space, "    block_references.clear();\n", "    link_sites.clear();\n    link_heads.clear();\n")
edit(space, """    ASSERT(reverse_block_entries.insert({block_info.entry_point, block.Location()}).second);
    {
""", """    if (!block_info.fastmem_patch_info.empty()) {
        ASSERT(reverse_block_entries.insert({block_info.entry_point, block.Location()}).second);
""")
edit(space, "        kept.relocations = {};\n", "        kept.relocations = {};\n        kept.block_relocations = {};\n")
edit(space, "        block_references[target_descriptor].insert(block_info.entry_point);\n",
     """        u32& head = link_heads.try_emplace(target_descriptor, NoSite).first->second;
        for (const auto& [ptr_offset, type] : list) {
            const auto place = static_cast<u32>((block_info.entry_point + ptr_offset -
                                                 reinterpret_cast<CodePtr>(mem.ptr())) / 4);
            link_sites.push_back({place | (type == BlockRelocationType::Branch ? 0 : u32{1} << 31), head});
            head = static_cast<u32>(link_sites.size() - 1);
        }
""")
text = space.read_text()
start = text.index("    for (auto code_ptr : block_references[target_descriptor]) {")
end = text.index("FakeCall AddressSpace::FastmemCallback")
space.write_text(text[:start] + """    const auto head = link_heads.find(target_descriptor);
    if (head == link_heads.end()) {
        return;
    }
    std::vector<BlockRelocation> one(1);
    for (u32 index = head->second; index != NoSite; index = link_sites[index].next) {
        const u32 place = link_sites[index].place;
        const auto site = reinterpret_cast<CodePtr>(mem.ptr()) + std::size_t{place & 0x7FFFFFFF} * 4;
        one[0] = {0, (place >> 31) ? BlockRelocationType::MoveToScratch1 : BlockRelocationType::Branch};
        LinkBlockLinks(site, target_ptr, one);
        mem.invalidate(reinterpret_cast<u32*>(site), (place >> 31) ? 8 : 4);
    }
}

""" + text[end:])

# A halt is noticed a moment later or earlier, it makes no difference: no need to order every jump
# between blocks after all memory accesses before it. (The dispatcher still looks properly.)
a64emit = arm/"emit_arm64_a64.cpp"
text = a64emit.read_text()
assert text.count("code.LDAR(Wscratch0, Xhalt);") == 2
a64emit.write_text(text.replace("code.LDAR(Wscratch0, Xhalt);", "code.LDR(Wscratch0, Xhalt);"))

# Guest loads and stores: 8 instructions instead of 11 for the way through the page table
edit(mem64, """    // index = index << log2
    code.LSL(Xscratch0, Xscratch0, ctx.conf.page_table_log2_stride);
    // load x0 = *<(u8*)pagetable + index>
    code.LDR(Xscratch0, Xpagetable, Xscratch0);
""", """    if (ctx.conf.page_table_log2_stride == 3) {
        code.LDR(Xscratch0, Xpagetable, Xscratch0, oaknut::IndexExt::LSL, 3);
    } else {
        code.LSL(Xscratch0, Xscratch0, ctx.conf.page_table_log2_stride);
        code.LDR(Xscratch0, Xpagetable, Xscratch0);
    }
""")
# (addresses beyond the address space are taken modulo its size, as the unchecked fastmem of the other
# platforms doesn't check them either; a game never uses one)
edit(Path("src/core/arm/dynarmic/arm_dynarmic_64.cpp"), "        config.silently_mirror_page_table = false;",
     "        config.silently_mirror_page_table = true;")

# ---- Asynchronous shaders, all of it ----
# Upstream only hands the last step to other threads. The translation of the game's shaders, most of
# the work, stayed on the GPU thread, in the middle of the frame. Now a draw whose effect is new takes
# along a copy of what the translation reads (code, constants, texture descriptions) and everything
# happens on the worker threads; the draw is left out until then. Left out only where the next frame
# draws it again: into a picture as big as a screen that the game has drawn into for some frames. What
# is drawn once and kept (a small picture used as a texture later, an effect over the whole screen) is
# waited for, ahead of everything else in line. Left out, it stayed grey for the rest of the race.
Path("src/common/hinoki_stats.h").write_text("""// SPDX-License-Identifier: GPL-3.0-or-later
#pragma once
#include <atomic>
#include <cstdint>
namespace Common {
inline std::atomic<std::uint64_t> hk_built_behind{0}, hk_built_waiting{0}, hk_left_out{0};
}
""")
env_h = Path("src/video_core/shader_environment.h")
env_c = Path("src/video_core/shader_environment.cpp")
edit(env_h, """    ~GraphicsEnvironment() override = default;
""", """    ~GraphicsEnvironment() override = default;

    /// The descriptions of all textures, for every stage of one draw. Null when there are too many.
    using Textures = std::shared_ptr<const std::vector<Tegra::Texture::TICEntry>>;
    [[nodiscard]] static Textures CopyTextures(Tegra::Engines::Maxwell3D& maxwell3d,
                                               Tegra::MemoryManager& gpu_memory);

    /// Copies all that a translation can ask for, so that it can happen later on another thread
    void Freeze(Textures textures);
""")
edit(env_h, """private:
    Tegra::Engines::Maxwell3D* maxwell3d{};
    size_t stage_index{};
""", """private:
    struct Frozen {
        struct Buffer {
            bool enabled{};
            u32 size{};
            std::vector<u8> data;
        };
        std::array<Buffer, Tegra::Engines::Maxwell3D::Regs::MaxConstBuffers> buffers;
        Textures textures;
        bool via_header_index{};
        u32 viewport_transform{};
        ::Common::unordered_map<u64, Tegra::Engines::Maxwell3D::HLEReplacementAttributeType> replace_table;
    };
    Tegra::Texture::TICEntry TextureInfo(u32 handle);

    std::shared_ptr<const Frozen> frozen;
    Tegra::Engines::Maxwell3D* maxwell3d{};
    size_t stage_index{};
""")
edit(env_h, '#include "video_core/engines/maxwell_3d.h"\n', '#include "video_core/engines/maxwell_3d.h"\n#include "video_core/textures/texture.h"\n')
edit(env_h, "#include <array>\n", "#include <array>\n#include <memory>\n#include <vector>\n") if env_h.read_text().count("#include <array>\n") == 1 else None
edit(env_h, "    bool has_unbound_instructions = false;\n", "    bool has_unbound_instructions = false;\n    bool detached = false; // on another thread: no reads of the game's memory\n")
edit(env_c, "    has_unbound_instructions = true;\n    return gpu_memory->Read<u64>(program_base + address);\n",
     """    if (detached) {
        throw Shader::LogicError("Instruction outside the copied code at {}", address);
    }
    has_unbound_instructions = true;
    return gpu_memory->Read<u64>(program_base + address);
""")
edit(env_c, """u32 GraphicsEnvironment::ReadCbufValue(u32 cbuf_index, u32 cbuf_offset) {
""", """GraphicsEnvironment::Textures GraphicsEnvironment::CopyTextures(
    Tegra::Engines::Maxwell3D& maxwell3d, Tegra::MemoryManager& gpu_memory) {
    const auto& header{maxwell3d.regs.tex_header};
    const size_t count = static_cast<size_t>(header.limit) + 1;
    if (count > 0x10000) {
        return nullptr;
    }
    auto copy = std::make_shared<std::vector<Tegra::Texture::TICEntry>>(count);
    gpu_memory.ReadBlockUnsafe(header.Address(), copy->data(), count * sizeof(Tegra::Texture::TICEntry));
    return copy;
}

void GraphicsEnvironment::Freeze(Textures textures) {
    auto copy = std::make_shared<Frozen>();
    const auto& buffers{maxwell3d->state.shader_stages[stage_index].const_buffers};
    for (size_t index = 0; index < buffers.size(); ++index) {
        const auto& from{buffers[index]};
        auto& to{copy->buffers[index]};
        to.enabled = from.enabled;
        to.size = from.size;
        if (from.enabled && from.size != 0) {
            to.data.resize(std::min<size_t>(from.size, 0x10000));
            gpu_memory->ReadBlockUnsafe(from.address, to.data.data(), to.data.size());
        }
    }
    copy->textures = std::move(textures);
    copy->via_header_index =
        maxwell3d->regs.sampler_binding == Maxwell::SamplerBinding::ViaHeaderBinding;
    copy->viewport_transform = maxwell3d->regs.viewport_scale_offset_enabled;
    if (has_hle_engine_state) {
        copy->replace_table = maxwell3d->replace_table;
    }
    frozen = std::move(copy);
    detached = true;
}

Tegra::Texture::TICEntry GraphicsEnvironment::TextureInfo(u32 raw) {
    if (frozen) {
        const auto handle{Tegra::Texture::TexturePair(raw, frozen->via_header_index)};
        if (handle.first >= frozen->textures->size()) {
            throw Shader::LogicError("Texture {} is not in the copy", handle.first);
        }
        return (*frozen->textures)[handle.first];
    }
    const auto& regs{maxwell3d->regs};
    const bool via_header_index{regs.sampler_binding == Maxwell::SamplerBinding::ViaHeaderBinding};
    return ReadTextureInfo(regs.tex_header.Address(), regs.tex_header.limit, via_header_index, raw);
}

u32 GraphicsEnvironment::ReadCbufValue(u32 cbuf_index, u32 cbuf_offset) {
    if (frozen) {
        const auto& buffer{frozen->buffers[cbuf_index]};
        u32 copied{};
        if (!buffer.enabled) {
            throw Shader::LogicError("Constant buffer {} is not in the copy", cbuf_index);
        }
        if (cbuf_offset < buffer.size && cbuf_offset + sizeof(copied) <= buffer.data.size()) {
            std::memcpy(&copied, buffer.data.data() + cbuf_offset, sizeof(copied));
        }
        cbuf_values.emplace(MakeCbufKey(cbuf_index, cbuf_offset), copied);
        return copied;
    }
""")
edit(env_c, "#include <algorithm>\n", "#include <algorithm>\n#include <cstring>\n")
edit(env_c, """    auto it = maxwell3d->replace_table.find(key);
    if (it == maxwell3d->replace_table.end()) {
""", """    const auto& replacements{frozen ? frozen->replace_table : maxwell3d->replace_table};
    auto it = replacements.find(key);
    if (it == replacements.end()) {
""")
text = env_c.read_text()
old = """    const auto& regs{maxwell3d->regs};
    const bool via_header_index{regs.sampler_binding == Maxwell::SamplerBinding::ViaHeaderBinding};
    auto entry =
        ReadTextureInfo(regs.tex_header.Address(), regs.tex_header.limit, via_header_index, handle);
"""
assert text.count(old) == 2
text = text.replace(old, "    auto entry = TextureInfo(handle);\n")
old = """    const auto& regs{maxwell3d->regs};
    viewport_transform_state = regs.viewport_scale_offset_enabled;
"""
assert text.count(old) == 1
env_c.write_text(text.replace(old, """    viewport_transform_state =
        frozen ? frozen->viewport_transform : maxwell3d->regs.viewport_scale_offset_enabled;
"""))

# Work the picture waits for goes to the front of the line
worker = Path("src/common/thread_worker.h")
edit(worker, "    std::queue<Task> requests;", "    std::deque<Task> requests;")
edit(worker, "                        requests.pop();", "                        requests.pop_front();")
edit(worker, "            requests.emplace(std::move(work));", "            requests.emplace_back(std::move(work));")
edit(worker, "    void QueueWork(Task work) {", """    void QueueUrgent(Task work) {
        {
            std::unique_lock lock{queue_mutex};
            requests.emplace_front(std::move(work));
            ++work_scheduled;
        }
        condition.notify_one();
    }

    void QueueWork(Task work) {""")
edit(worker, "#include <queue>\n", "#include <deque>\n#include <queue>\n")

pipe = Path("src/video_core/renderer_vulkan/vk_graphics_pipeline.cpp")
edit(pipe, "        worker_thread->QueueWork(std::move(func));\n", "        worker_thread->QueueUrgent(std::move(func));\n")
# The shaders' source was kept for as long as the pipeline, for nothing
edit(pipe, "    configure_func = ConfigureFunc(spv_modules, stage_infos);\n", "")
edit(pipe, "    auto func{[this, shader_notify, &render_pass_cache, pipeline_statistics] {\n",
     "    configure_func = ConfigureFunc(spv_modules, stage_infos);\n\n    auto func{[this, shader_notify, &render_pass_cache, pipeline_statistics] {\n")
edit(pipe, """        if (pipeline_statistics) {
            pipeline_statistics->Collect(device, *pipeline);
        }

        std::scoped_lock lock{build_mutex};
""", """        if (pipeline_statistics) {
            pipeline_statistics->Collect(device, *pipeline);
        }
        for (auto& module : spv_modules) {
            module = {};
        }

        std::scoped_lock lock{build_mutex};
""")

cache_h = Path("src/video_core/renderer_vulkan/vk_pipeline_cache.h")
cache_c = Path("src/video_core/renderer_vulkan/vk_pipeline_cache.cpp")
edit(cache_h, """    void LoadDiskResources(u64 title_id, std::stop_token stop_loading,
                           const VideoCore::DiskResourceLoadCallback& callback);

private:
""", """    void LoadDiskResources(u64 title_id, std::stop_token stop_loading,
                           const VideoCore::DiskResourceLoadCallback& callback);

    /// A frame of the game is done
    void HKTick() {
        ++hk_frame;
    }

private:
    /// A pipeline that a worker makes from start to end
    struct Ahead {
        std::atomic<int> state{0}; // 1: done, 2: has to be made the old way
        std::unique_ptr<GraphicsPipeline> pipeline;
    };
    /// A picture the game draws into, and for how many frames in a row it has
    struct Target {
        GPUVAddr address;
        u32 frame;
        u32 streak;
    };
    void HKFollowTarget();
    [[nodiscard]] bool HKDrawnAgain() const;
    [[nodiscard]] bool HKBuildBehind();

    std::vector<Target> hk_targets;
    GPUVAddr hk_target{};
    u32 hk_target_frame{};
    u32 hk_streak{};
    u32 hk_frame{};
""")
edit(cache_h, "    ShaderPools main_pools;\n", "    ::Common::unordered_map<GraphicsPipelineCacheKey, std::shared_ptr<Ahead>> hk_ahead;\n\n    ShaderPools main_pools;\n")
edit(cache_h, "#include <memory>\n", "#include <atomic>\n#include <memory>\n")
edit(cache_c, """GraphicsPipeline* PipelineCache::CurrentGraphicsPipeline() {
""", """void PipelineCache::HKFollowTarget() {
    const auto& regs{maxwell3d->regs};
    const auto& target{regs.rt[regs.rt_control.Map(0)]};
    const GPUVAddr address = regs.rt_control.count != 0 ? target.Address() : 0;
    if (address == hk_target && hk_target_frame == hk_frame) {
        return;
    }
    hk_target = address;
    hk_target_frame = hk_frame;
    hk_streak = 0;
    if (address == 0) {
        return;
    }
    for (auto& known : hk_targets) {
        if (known.address != address) {
            continue;
        }
        if (known.frame != hk_frame) {
            // (games take turns between two or three pictures)
            known.streak = hk_frame - known.frame <= 3 ? known.streak + 1 : 1;
            known.frame = hk_frame;
        }
        hk_streak = known.streak;
        return;
    }
    if (hk_targets.size() < 128) {
        hk_targets.push_back({address, hk_frame, 1});
    } else {
        *std::ranges::min_element(hk_targets, {}, &Target::frame) = {address, hk_frame, 1};
    }
    hk_streak = 1;
}

bool PipelineCache::HKDrawnAgain() const {
    if (!use_asynchronous_shaders || hk_streak < 8) {
        return false;
    }
    const auto& regs{maxwell3d->regs};
    if (regs.transform_feedback_enabled != 0) {
        return false;
    }
    const auto& target{regs.rt[regs.rt_control.Map(0)]};
    if (target.width < 640 || target.height < 360) {
        return false;
    }
    // Two triangles are an effect over the whole picture, unless there are many of them
    const auto& draw_state{maxwell3d->draw_manager.draw_state};
    const u32 count = draw_state.draw_indexed ? draw_state.index_buffer.count
                                              : draw_state.vertex_buffer.count;
    return count > 6 || draw_state.instance_count > 1;
}

bool PipelineCache::HKBuildBehind() {
    auto textures{VideoCommon::GraphicsEnvironment::CopyTextures(*maxwell3d, *gpu_memory)};
    if (!textures) {
        return false;
    }
    auto environments{std::make_shared<GraphicsEnvironments>()};
    GetGraphicsEnvironments(*environments, graphics_key.unique_hashes);
    for (size_t index = 0; index < Maxwell::MaxShaderProgram; ++index) {
        if (graphics_key.unique_hashes[index] != 0) {
            environments->envs[index].Freeze(textures);
        }
    }
    auto ahead{std::make_shared<Ahead>()};
    hk_ahead.insert_or_assign(graphics_key, ahead);
    workers.QueueWork([this, key = graphics_key, environments, ahead] {
        std::unique_ptr<GraphicsPipeline> made;
        try {
            ShaderPools pools;
            made = CreateGraphicsPipeline(pools, key, environments->Span(), nullptr, false);
        } catch (const std::exception& exception) {
            LOG_WARNING(Render_Vulkan, "Made in place instead: {}", exception.what());
        }
        if (!made) {
            ahead->state.store(2, std::memory_order_release);
            return;
        }
        if (!pipeline_cache_filename.empty()) {
            serialization_thread.QueueWork([this, key, environments] {
                boost::container::static_vector<const GenericEnvironment*, Maxwell::MaxShaderProgram>
                    env_ptrs;
                for (size_t index = 0; index < Maxwell::MaxShaderProgram; ++index) {
                    if (key.unique_hashes[index] != 0) {
                        env_ptrs.push_back(&environments->envs[index]);
                    }
                }
                SerializePipeline(key, env_ptrs, pipeline_cache_filename, CACHE_VERSION);
            });
        }
        ++Common::hk_built_behind;
        ahead->pipeline = std::move(made);
        ahead->state.store(1, std::memory_order_release);
    });
    QueueVulkanPipelineCacheFlush();
    return true;
}

GraphicsPipeline* PipelineCache::CurrentGraphicsPipeline() {
    HKFollowTarget();
""")
edit(cache_c, """    if (is_new) {
        pipeline = CreateGraphicsPipeline();
    }
    if (!pipeline) {
        return nullptr;
    }
""", """    if (is_new) {
        if (HKDrawnAgain() && HKBuildBehind()) {
            ++Common::hk_left_out;
            return nullptr;
        }
        ++Common::hk_built_waiting;
        pipeline = CreateGraphicsPipeline();
    } else if (!pipeline) {
        const auto it{hk_ahead.find(graphics_key)};
        if (it == hk_ahead.end()) {
            return nullptr; // can't be made at all
        }
        const auto ahead{it->second};
        int state = ahead->state.load(std::memory_order_acquire);
        if (state == 0 && HKDrawnAgain()) {
            ++Common::hk_left_out;
            return nullptr;
        }
        // Needed now after all: a moment for the worker that has it, then made here
        for (int i = 0; state == 0 && i < 100; ++i) {
            std::this_thread::sleep_for(std::chrono::microseconds(250));
            state = ahead->state.load(std::memory_order_acquire);
        }
        if (state == 1) {
            pipeline = std::move(ahead->pipeline);
        } else {
            ++Common::hk_built_waiting;
            pipeline = CreateGraphicsPipeline();
        }
        hk_ahead.erase(graphics_key);
    }
    if (!pipeline) {
        return nullptr;
    }
""")
text = cache_c.read_text()
start = text.index("    // If games are using a small index count, we can assume these are full screen quads.")
end = text.index("std::unique_ptr<GraphicsPipeline> PipelineCache::CreateGraphicsPipeline(", start)
cache_c.write_text(text[:start] + """    if (HKDrawnAgain()) {
        ++Common::hk_left_out;
        return nullptr;
    }
    return pipeline;
}

""" + text[end:])
edit(cache_c, '#include "common/thread_worker.h"\n', '#include "common/thread_worker.h"\n#include "common/hinoki_stats.h"\n')
# The workers hand finished pipelines to the thread that writes them: they have to be gone before it
edit(cache_h, """    Common::ThreadWorker workers;
    Common::ThreadWorker serialization_thread;
""", """    Common::ThreadWorker serialization_thread;
    Common::ThreadWorker workers;
""")
edit(cache_c, """      workers(device.HasBrokenParallelShaderCompiling() ? 1ULL : GetTotalPipelineWorkers(),
              "VkPipelineBuilder", {}, Common::ThreadPlacement::Background),
      serialization_thread(1, "VkPipelineSerialization", {},
                           Common::ThreadPlacement::Background) {
""", """      serialization_thread(1, "VkPipelineSerialization", {},
                           Common::ThreadPlacement::Background),
      workers(device.HasBrokenParallelShaderCompiling() ? 1ULL : GetTotalPipelineWorkers(),
              "VkPipelineBuilder", {}, Common::ThreadPlacement::Background) {
""")
# Nothing new was built since the last time: no need to write the whole cache again when a game closes
edit(cache_c, """PipelineCache::~PipelineCache() {
    if (use_vulkan_pipeline_cache && !vulkan_pipeline_cache_filename.empty()) {""", """PipelineCache::~PipelineCache() {
    if (use_vulkan_pipeline_cache && !vulkan_pipeline_cache_filename.empty() &&
        pipelines_since_flush != 0) {""")
edit(Path("src/video_core/renderer_vulkan/vk_rasterizer.cpp"), "void RasterizerVulkan::TickFrame() {\n",
     "void RasterizerVulkan::TickFrame() {\n    pipeline_cache.HKTick();\n")

# ---- Memory: a table of 64 MB per GPU address space was filled with zeros ----
gmmu = Path("src/video_core/memory_manager.h")
edit(gmmu, "    std::vector<u64> entries;\n    std::vector<u64> big_entries;\n", """    // Zero until written, and only what is written takes memory
    class LazyTable {
    public:
        LazyTable() = default;
        LazyTable(const LazyTable&) = delete;
        LazyTable& operator=(const LazyTable&) = delete;
        ~LazyTable();
        void resize(size_t count, u64);
        u64& operator[](size_t index) {
            return data[index];
        }
        const u64& operator[](size_t index) const {
            return data[index];
        }

    private:
        u64* data{};
        size_t bytes{};
    };
    LazyTable entries;
    std::vector<u64> big_entries;
""")
gmmu_c = Path("src/video_core/memory_manager.cpp")
edit(gmmu_c, "MemoryManager::~MemoryManager() = default;\n", """MemoryManager::~MemoryManager() = default;

MemoryManager::LazyTable::~LazyTable() {
    if (data) {
        munmap(data, bytes);
    }
}

void MemoryManager::LazyTable::resize(size_t count, u64) {
    bytes = count * sizeof(u64);
    void* const map = mmap(nullptr, bytes, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0);
    if (map == MAP_FAILED) {
        throw std::bad_alloc{};
    }
    data = static_cast<u64*>(map);
}
""")
edit(gmmu_c, "namespace Tegra {\nusing Tegra::Memory::GuestMemoryFlags;\n", "#include <new>\n#include <sys/mman.h>\n\nnamespace Tegra {\nusing Tegra::Memory::GuestMemoryFlags;\n")

# ---- Closing a game ----
# Which part takes how long, for the log
core_cpp = Path("src/core/core.cpp")
text = core_cpp.read_text()
start = text.index("    void ShutdownMainProcess() {")
end = text.index('LOG_DEBUG(Core, "Shutdown OK");', start)
body = text[start:end]
for line, name in [("        kernel.SuspendEmulation(true);\n", "stop"), ("        kernel.CloseServices();\n", "services"),
                   ("        kernel.ShutdownCores();\n", "cores"), ("        app_loader.reset();\n", "game file"),
                   ("        audio_core.reset();\n", "audio"), ("        gpu_core.reset();\n", "graphics"),
                   ("        host1x_core.reset();\n", "video"), ("        cpu_manager.Shutdown();\n", "threads"),
                   ("        kernel.Shutdown();\n", "kernel")]:
    assert body.count(line) == 1, line
    body = body.replace(line, line + f'        hk_step("{name}");\n')
body = body.replace("    void ShutdownMainProcess() {\n", """    void ShutdownMainProcess() {
        std::string hk_steps;
        auto hk_last = std::chrono::steady_clock::now();
        const auto hk_step = [&](const char* name) {
            const auto now = std::chrono::steady_clock::now();
            hk_steps += fmt::format(" {} {} ms", name,
                                    std::chrono::duration_cast<std::chrono::milliseconds>(now - hk_last).count());
            hk_last = now;
        };
""", 1)
text = text[:start] + body + 'LOG_WARNING(Core, "Closed the game:{}", hk_steps);\n        ' + text[end:]
core_cpp.write_text(text)
if "#include <chrono>" not in text:
    edit(core_cpp, "#include <array>\n", "#include <array>\n#include <chrono>\n")

# The player leaves at once; the rest happens behind the library (SwitchTeardown in the app)
edit(session, """        phase = .stopping
        status = "shutting down"
""", """        phase = .stopping
        status = "shutting down"
        NotificationCenter.default.post(name: Notification.Name("HinokiSwitchClosing"), object: NSNumber(value: true))
        // iOS lets it finish when the app is left right after
        var background = UIBackgroundTaskIdentifier.invalid
        background = UIApplication.shared.beginBackgroundTask(withName: "Closing a Switch game") {
            UIApplication.shared.endBackgroundTask(background)
            background = .invalid
        }
""")
edit(session, """                UIApplication.shared.isIdleTimerDisabled = false
            }
        }
    }
""", """                UIApplication.shared.isIdleTimerDisabled = false
                NotificationCenter.default.post(name: Notification.Name("HinokiSwitchClosing"), object: NSNumber(value: false))
                if background != .invalid {
                    UIApplication.shared.endBackgroundTask(background)
                    background = .invalid
                }
            }
        }
    }
""")

# ---- The big one for the GPU: ordinary math in the games' shaders ----
# Every add and multiply of a game's shader was marked "never combine". For Metal, SPIRV-Cross turns
# each of those into a call of a function that may not be optimized ([[clang::optnone]] spvFAdd and
# spvFMul), and every shader also asked for Metal's strictest math. The GPU did several times the work
# for the same picture, with nothing to see in the processor's numbers. Now a pixel or compute shader
# gets "relaxed" math (NaN and infinity still count, unlike with fast math), a vertex shader keeps the
# strict one with an invariant position, so that passes over the same surface still meet exactly. High
# GPU accuracy keeps everything as it was.
quick = "ctx.profile.hk_quick_math"
edit(Path("src/shader_recompiler/profile.h"), "struct Profile {\n", "struct Profile {\n    bool hk_quick_math{};  // Hinoki: see EmitSPIRV\n")
pipelines = Path("src/video_core/renderer_vulkan/vk_pipeline_cache.cpp")
edit(pipelines, """    profile = Shader::Profile{
""", """    profile = Shader::Profile{
        .hk_quick_math = driver_id == VK_DRIVER_ID_MOLTENVK &&
                         (Settings::values.gpu_accuracy.GetValue() != Settings::GpuAccuracy::High ||
                          HKHighRequired()),
""")
text = pipelines.read_text()
first = text.index("\nnamespace Vulkan {")
pipelines.write_text(text[:first] + '\nextern "C" bool HKHighRequired();\n' + text[first:])
edit(Path("src/shader_recompiler/backend/spirv/emit_spirv_floating_point.cpp"), "    if (flags.no_contraction) {",
     f"    if (flags.no_contraction && !{quick}) {{")
emit = Path("src/shader_recompiler/backend/spirv/emit_spirv.cpp")
edit(emit, """        SetupSignedNanCapabilities(profile, program, ctx, main);
""", """        if (profile.hk_quick_math &&
            (program.stage == Stage::Fragment || program.stage == Stage::Compute)) {
            // NSZ, AllowRecip, AllowContract, AllowReassoc and AllowTransform, without NotNaN and
            // NotInf: MoltenVK takes what the whole shader allows from this (MTLMathModeRelaxed)
            ctx.Decorate(main, spv::Decoration::FPFastMathMode, 0x7000CU);
        } else {
            SetupSignedNanCapabilities(profile, program, ctx, main);
        }
""")
edit(Path("src/shader_recompiler/backend/spirv/spirv_emit_context.cpp"),
     "        output_position = DefineOutput(*this, F32[4], invocations, spv::BuiltIn::Position);\n",
     """        output_position = DefineOutput(*this, F32[4], invocations, spv::BuiltIn::Position);
        if (profile.hk_quick_math && stage != Stage::TessellationControl) {
            Decorate(output_position, spv::Decoration::Invariant);
        }
""")
# Shaders made by earlier builds are of no use to the new ones (the list of the game's shaders is kept)
edit(pipelines, "LoadVulkanPipelineCache(vulkan_pipeline_cache_filename, CACHE_VERSION)",
     "LoadVulkanPipelineCache(vulkan_pipeline_cache_filename, CACHE_VERSION + 100)")
text = pipelines.read_text()
text, changed = re.subn(r"(SerializeVulkanPipelineCache\(vulkan_pipeline_cache_filename, vulkan_pipeline_cache,\s*)CACHE_VERSION\)",
                        r"\1CACHE_VERSION + 100)", text)
assert changed >= 1, "driver cache version"
pipelines.write_text(text)

# ---- Memory: every thread of a game has two 2 MiB stacks here, and all of it was filled with zeros
# at its start: 120 threads made 490 MiB of memory really in use, of which a few percent are needed.
fiber = Path("src/common/fiber.cpp")
edit(fiber, "    std::array<u8, DEFAULT_STACK_SIZE> stack{};", "    std::array<u8, DEFAULT_STACK_SIZE> stack;")
edit(fiber, "    std::array<u8, DEFAULT_STACK_SIZE> rewind_stack{};", "    std::array<u8, DEFAULT_STACK_SIZE> rewind_stack;")

# ---- Metal's commands are made when work is handed in, and that was once per frame: the game, that
# and the GPU took turns. It is handed in along the way now, between two render targets.
raster = Path("src/video_core/renderer_vulkan/vk_rasterizer.cpp")
edit(raster, """    if ((++draw_counter & CHECK_MASK) != CHECK_MASK) {
        return;
    }
""", """    ++draw_counter;
    if (draw_counter >= 128 && maxwell3d && maxwell3d->dirty.flags[VideoCommon::Dirty::RenderTargets]) {
        scheduler.Flush();
        draw_counter = 0;
        return;
    }
    if ((draw_counter & CHECK_MASK) != CHECK_MASK) {
        return;
    }
""")

# ---- The picture's way to MetalFX: a third place, so a picture on its way does not hold up the next.
# (Not more: the GPU would fall behind without end.) How long that waits, and how long the GPU takes
# for a picture, is in the log.
edit(Path("src/common/hinoki_stats.h"), "#include <cstdint>\n", "#include <chrono>\n#include <cstdint>\n")
edit(Path("src/common/hinoki_stats.h"), "hk_left_out{0};\n", """hk_left_out{0};
// Microseconds since the last line in the log
inline std::atomic<std::uint64_t> hk_present_wait{0}, hk_gpu_behind{0}, hk_early_submits{0};
inline void HKAddTime(std::atomic<std::uint64_t>& total, std::chrono::steady_clock::time_point since) {
    const auto spent = std::chrono::steady_clock::now() - since;
    total += static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(spent).count());
}
""")
edit(tex, """                    Common::hk_left_out.load());
""", """                    Common::hk_left_out.load());
        const double frames = static_cast<double>(frame_tick - hk_last_line);
        hk_last_line = frame_tick;
        LOG_WARNING(Render_Vulkan,
                    "Hinoki waits, per picture: {:.1f} ms for a free place to draw, {:.1f} ms from handing it "
                    "in until the GPU was done (MetalFX or motion interpolation only); {:.1f} early hand-ins",
                    static_cast<double>(Common::hk_present_wait.exchange(0)) / 1000.0 / frames,
                    static_cast<double>(Common::hk_gpu_behind.exchange(0)) / 1000.0 / frames,
                    static_cast<double>(Common::hk_early_submits.exchange(0)) / frames);
""")
edit(Path("src/video_core/texture_cache/texture_cache_base.h"), "    void HKTuneBudget();", "    void HKTuneBudget();\n    u64 hk_last_line = 0;")
edit(raster, "        scheduler.Flush();\n        draw_counter = 0;\n        return;\n    }\n    if ((draw_counter & CHECK_MASK)",
     "        scheduler.Flush();\n        ++Common::hk_early_submits;\n        draw_counter = 0;\n        return;\n    }\n    if ((draw_counter & CHECK_MASK)")
for user in [raster, Path("src/video_core/renderer_vulkan/renderer_vulkan.cpp")]:
    text = user.read_text()
    first = text.index('#include "common/')
    user.write_text(text[:first] + '#include "common/hinoki_stats.h"\n' + text[first:])
view = Path("src/video_core/renderer_vulkan/renderer_vulkan.cpp")
edit(view, "    Frame* frame = present_manager.GetRenderFrame();\n",
     """    const auto frame_start = std::chrono::steady_clock::now();
    Frame* frame = present_manager.GetRenderFrame();
    Common::HKAddTime(Common::hk_present_wait, frame_start);
""")

# ---- Mods from Hinoki's library ----
# They are kept by game file (Eden/mods/<library id>, see HinokiHost.m). Mods put into Eden's own load
# folder by title ID still count.
fsc = Path("src/core/hle/service/filesystem/filesystem.cpp")
edit(fsc, """    return bis_factory->GetModificationLoadRoot(title_id);
""", """    auto root = bis_factory->GetModificationLoadRoot(title_id);
    // Not for system software: the HOME menu and applets have titles below this
    if (const char* own = title_id >= 0x0100000000010000ULL ? HKModFolder() : nullptr) {
        if (auto mods = system.GetFilesystem()->OpenDirectory(own, FileSys::OpenMode::Read)) {
            std::vector<FileSys::VirtualDir> layers{std::move(mods)};
            if (root != nullptr) {
                layers.push_back(std::move(root));
            }
            return FileSys::LayeredVfsDirectory::MakeLayeredDirectory(std::move(layers));
        }
    }
    return root;
""")
edit(fsc, '#include "core/file_sys/vfs/vfs.h"\n', '#include "core/file_sys/vfs/vfs.h"\n#include "core/file_sys/vfs/vfs_layered.h"\n')
text = fsc.read_text()
first = text.index("\nnamespace Service::FileSystem {")
fsc.write_text(text[:first] + '\nextern "C" const char* HKModFolder();\n' + text[first:])
edit(engine, "        Settings::SetCurrentProgramID(params.program_id);\n", "        Settings::SetCurrentProgramID(params.program_id);\n        HKRememberProgram(params.program_id);\n")
text = engine.read_text()
first = text.index("\nnamespace Core {")
engine.write_text(text[:first] + '\nextern "C" void HKRememberProgram(unsigned long long program);\n' + text[first:])

# ---- Closing a game always ends ----
# With the menu open the console rests, but its audio renderer goes on, and nobody plays what it makes:
# after a few buffers it waited for room. "Stop game" waited for the renderer, the renderer for a
# player that was gone, and Hinoki for both: no other game started any more. The same goes for every
# wait here for a thread that has ended by then: vsync and the game's threads for the graphics thread,
# the game for a free picture, video for the graphics counter. While a game closes, none of them waits.
stats = Path("src/common/hinoki_stats.h")
edit(stats, "// Microseconds since the last line in the log\n", """// A game is being taken apart: nothing may wait for a thread that could be gone already
inline std::atomic<bool> hk_closing{false};
// Microseconds since the last line in the log
""")
sink = Path("src/audio_core/sink/sink_stream.cpp")
edit(sink, "        release_cv.wait(lk, stop_token, can_continue);\n",
     """        while (!can_continue() && !stop_token.stop_requested() && !Common::hk_closing) {
            release_cv.wait_for(lk, std::chrono::milliseconds(20));
        }
""")
edit(Path("src/audio_core/adsp/apps/audio_renderer/audio_renderer.cpp"),
     "                std::this_thread::sleep_for(std::chrono::milliseconds(200));", "                std::this_thread::sleep_for(std::chrono::milliseconds(5));")
arender = Path("src/audio_core/renderer/system.cpp")
edit(arender, "        terminate_event.Wait();\n", """        if (!terminate_event.WaitFor(std::chrono::seconds(3))) {
            LOG_ERROR(Service_Audio, "The audio renderer did not stop in time");
        }
""")
queue = Path("src/core/hle/service/nvnflinger/buffer_queue_core.cpp")
edit(queue, "    dequeue_condition.wait(lk, [&] { return dequeue_possible.load(); });\n",
     """    while (!dequeue_possible.load()) {
        if (Common::hk_closing) {
            return false;
        }
        dequeue_condition.wait_for(lk, std::chrono::milliseconds(50));
    }
""")
syncpoints = Path("src/video_core/host1x/syncpoint_manager.cpp")
edit(syncpoints, "    wait_cv.wait(lk, pred);\n", """    while (!pred() && !Common::hk_closing) {
        wait_cv.wait_for(lk, std::chrono::milliseconds(50));
    }
""")
gpu = Path("src/video_core/gpu.cpp")
edit(gpu, "        sync_request_cv.wait(lck, [this, fence] { return CurrentSyncRequestFence() >= fence; });\n",
     """        // Once the graphics thread has ended nobody will do it (and nobody writes into the waiter)
        sync_request_cv.wait(lck, [this, fence] {
            return CurrentSyncRequestFence() >= fence || shutting_down.load(std::memory_order_relaxed);
        });
""")
edit(gpu, """        gpu_thread.NotifyShutdown();
        std::unique_lock lk{sync_mutex};
        shutting_down.store(true, std::memory_order::relaxed);
        sync_cv.notify_all();
""", """        gpu_thread.NotifyShutdown();
        std::unique_lock lk{sync_mutex};
        {
            std::scoped_lock requests{sync_request_mutex};
            shutting_down.store(true, std::memory_order::relaxed);
        }
        sync_request_cv.notify_all();
        sync_cv.notify_all();
""")
gthread = Path("src/video_core/gpu_thread.cpp")
edit(gthread, """        thread.request_stop();
        thread.join();
""", """        thread.request_stop();
        thread.join();
        // Someone may stand in front of a full queue
        CommandDataContainer unwanted;
        while (state.queue.TryPop(unwanted)) {
        }
""")
edit(gthread, """    std::unique_lock lk(state.write_lock);
    const u64 fence{++state.last_fence};
""", """    if (thread.get_stop_token().stop_requested()) {
        return state.last_fence; // the graphics thread is gone
    }
    std::unique_lock lk(state.write_lock);
    const u64 fence{++state.last_fence};
""")
for user in [sink, arender, queue, syncpoints, Path("src/core/core.cpp")]:
    text = user.read_text()
    if "common/hinoki_stats.h" not in text:
        first = text.index('#include "')
        text = text[:first] + '#include <chrono>\n#include "common/hinoki_stats.h"\n' + text[first:]
        user.write_text(text)
# Each step is in the log before it starts: if one ever gets stuck, the last line names it
edit(engine, """        const auto hk_step = [&](const char* name) {
""", """        Common::hk_closing = true;
        LOG_WARNING(Core, "Closing the game");
        const auto hk_step = [&](const char* name) {
            LOG_WARNING(Core, "Closing the game: {} done", name);
""")
edit(engine, '        LOG_WARNING(Core, "Closed the game:{}", hk_steps);\n', '        Common::hk_closing = false;\n        LOG_WARNING(Core, "Closed the game:{}", hk_steps);\n')
# (After the pause: the game must not see half-finished calls. Its own threads only wait for the graphics
# thread, which is still there then.)

# ---- Closing safely ----
# The screen sends its size and visibility from the main thread, also while the emulation thread takes
# the window apart. And a crash report names the game, up to a few seconds after it closed.
edit(core, "RETRO_API void retro_init() {\n", """// The window is replaced on the emulation thread and resized from the main thread
static std::mutex hk_window_mutex;

RETRO_API void retro_init() {
""")
edit(core, """    g_emu_window = std::make_unique<LibretroCore::RetroEmuWindow>(
        g_metal_layer, LibretroCore::Video::BaseWidth(), LibretroCore::Video::BaseHeight());
""", """    {
        std::scoped_lock lock{hk_window_mutex};
        g_emu_window = std::make_unique<LibretroCore::RetroEmuWindow>(
            g_metal_layer, LibretroCore::Video::BaseWidth(), LibretroCore::Video::BaseHeight());
    }
""")
edit(core, "    g_emu_window.reset();\n    g_system.reset();\n", """    {
        std::scoped_lock lock{hk_window_mutex};
        g_emu_window.reset();
    }
    LOG_WARNING(Frontend, "Closing: window gone");
    g_system.reset();
    LOG_WARNING(Frontend, "Closing: system gone");
""")
edit(core, """void eden_libretro_resize(unsigned width, unsigned height) {
""", """void eden_libretro_resize(unsigned width, unsigned height) {
    std::scoped_lock lock{hk_window_mutex};
""")
edit(core, """void eden_libretro_set_visible(bool visible) {
""", """void eden_libretro_set_visible(bool visible) {
    std::scoped_lock lock{hk_window_mutex};
""")
edit(core, """void eden_libretro_set_metal_layer(void* metal_layer, unsigned width, unsigned height) {
""", """void eden_libretro_set_metal_layer(void* metal_layer, unsigned width, unsigned height) {
    std::scoped_lock lock{hk_window_mutex};
""")
edit(bridge, "    atomic_store(&g.state, EdenBridgeStateStarting);\n    const int rc = pthread_create", """    extern void HKPlaying(const char *);
    HKPlaying(rom_path);
    atomic_store(&g.state, EdenBridgeStateStarting);
    const int rc = pthread_create""")
edit(bridge, "    pthread_join(g.thread, NULL);\n    g.thread_valid = false;\n", """    pthread_join(g.thread, NULL);
    g.thread_valid = false;
    extern void HKPlaying(const char *);
    HKPlaying(NULL);
""")

# ---- Trouble with the graphics is not the end of the app ----
# 1. iOS answers GPU work from the background with "not permitted", and MoltenVK then gives the device up
# for good: the next picture threw an exception and the app was gone when the player came back. Work is
# held here until the app is on screen again.
# 2. An exception on the graphics threads (no memory for a texture, a lost device) ended the app. The
# threads stop working for the game now, the game closes, and the library says why.
stats = Path("src/common/hinoki_stats.h")
edit(stats, "inline std::atomic<bool> hk_closing{false};\n", """inline std::atomic<bool> hk_closing{false};
// The graphics can't go on: the game is closed (retro_run sees to it), and nothing waits for the GPU
inline std::atomic<bool> hk_failed{false};
// Before work goes to the GPU: not while the app is in the background
inline void HKHoldInBackground() {
    while (HKInBackground() && !hk_closing) std::this_thread::sleep_for(std::chrono::milliseconds(20));
}
""")
edit(stats, "#include <cstdint>\nnamespace Common {\n", '#include <cstdint>\n#include <thread>\nextern "C" bool HKInBackground();\nnamespace Common {\n')
sched = Path("src/video_core/renderer_vulkan/vk_scheduler.cpp")
edit(sched, """        std::scoped_lock lock{submit_mutex};
        switch (const VkResult result = master_semaphore->SubmitQueue(""", """        Common::HKHoldInBackground();
        std::scoped_lock lock{submit_mutex};
        switch (const VkResult result = master_semaphore->SubmitQueue(""")
edit(sched, """            const bool has_submit = work->HasSubmit();
            work->ExecuteAll(current_cmdbuf, current_upload_cmdbuf);

            // If the chunk was a submission, reallocate the command buffer.
            if (has_submit) {
                AllocateWorkerCommandBuffer();
            }
""", """            const bool has_submit = work->HasSubmit();
            if (Common::hk_failed) {
                work.reset(); // (whoever waits for the queue to empty still gets there)
                continue;
            }
            try {
                work->ExecuteAll(current_cmdbuf, current_upload_cmdbuf);

                // If the chunk was a submission, reallocate the command buffer.
                if (has_submit) {
                    AllocateWorkerCommandBuffer();
                }
            } catch (const std::exception& e) {
                LOG_CRITICAL(Render_Vulkan, "Graphics work failed, the game closes: {}", e.what());
                Common::hk_failed = true;
                work.reset();
                continue;
            }
""")
text = sched.read_text()
first = text.index('#include "video_core/')
sched.write_text(text[:first] + '#include "common/hinoki_stats.h"\n' + text[first:])
edit(Path("src/video_core/vulkan_common/vulkan_device.cpp"), "    std::this_thread::sleep_for(std::chrono::seconds{15});\n", "")
master = Path("src/video_core/renderer_vulkan/vk_master_semaphore.cpp")
edit(master, """    while (!semaphore.Wait(tick)) {
    }
""", """    while (!Common::hk_failed && !semaphore.Wait(tick, 100'000'000)) {
    }
""")
edit(master, "void MasterSemaphore::Wait(u64 tick) {\n", """void MasterSemaphore::Wait(u64 tick) {
    if (Common::hk_failed) {
        return; // this tick may never come
    }
""")
text = master.read_text()
first = text.index('#include "')
master.write_text(text[:first] + '#include "common/hinoki_stats.h"\n' + text[first:])
gpu_thread = Path("src/video_core/gpu_thread.cpp")
edit(gpu_thread, "            if (auto* submit_list = std::get_if<SubmitListCommand>(&next.data)) {", """            if (Common::hk_failed) {
                // The game closes. Nobody may wait for this meanwhile.
            } else try {
            if (auto* submit_list = std::get_if<SubmitListCommand>(&next.data)) {""")
edit(gpu_thread, """                ASSERT(false);
            }
            state.signaled_fence""", """                ASSERT(false);
            }
            } catch (const std::exception& e) {
                LOG_CRITICAL(HW_GPU, "The graphics thread failed, the game closes: {}", e.what());
                Common::hk_failed = true;
            }
            state.signaled_fence""")
text = gpu_thread.read_text()
if "hinoki_stats.h" not in text:
    first = text.index('#include "')
    gpu_thread.write_text(text[:first] + '#include "common/hinoki_stats.h"\n' + text[first:])
edit(core, "    // The guest asked to quit (System::Exit -> exit_requested", """    if (Common::hk_failed && g_environ_cb != nullptr) {
        HKProblem("The game ran into a graphics error and was closed. It is often a lack of memory: try a lower resolution.");
        g_environ_cb(RETRO_ENVIRONMENT_SHUTDOWN, nullptr);
        return;
    }

    // The guest asked to quit (System::Exit -> exit_requested""")
edit(core, 'extern "C" bool HKHighRequired() {', '#include "common/hinoki_stats.h"\nextern "C" void HKProblem(const char*);\nextern "C" bool HKHighRequired() {')
edit(core, "    g_system = std::make_unique<Core::System>();\n", "    Common::hk_failed = false;\n    Common::hk_closing = false;\n    g_system = std::make_unique<Core::System>();\n")

# ---- The crash on leaving a game ----
# The library (the game's own update or icon file, and for HOME every installed game) was let go after the
# system. Its files give themselves back to the file system they came from, which had gone with the system:
# "mutex lock failed: Invalid argument", on the way out of every game that had one. The library goes first
# now, and every file keeps its file system alive, so one that is let go late never finds it missing.
vfs_real = Path("src/core/file_sys/vfs/vfs_real.cpp")
edit(vfs_real.with_suffix(".h"), "class RealVfsFilesystem : public VfsFilesystem {",
     "class RealVfsFilesystem : public VfsFilesystem, public std::enable_shared_from_this<RealVfsFilesystem> {")
edit(vfs_real.with_suffix(".h"), "    std::unique_ptr<FileReference> reference;\n",
     "    std::shared_ptr<RealVfsFilesystem> keep; // (empty when nobody shares the file system)\n"
     "    std::unique_ptr<FileReference> reference;\n")
edit(vfs_real, "    : base(base_), reference(std::move(reference_)), path(path_),",
     "    : base(base_), keep(base_.weak_from_this().lock()), reference(std::move(reference_)), path(path_),")
edit(core, """    g_system.reset();
    LOG_WARNING(Frontend, "Closing: system gone");
    hk_library.reset();
    HKReleaseLibrary();
""", """    if (hk_library) {
        g_system->RegisterContentProvider(FileSys::ContentProviderUnionSlot::FrontendManual, nullptr);
        hk_library.reset();
    }
    LOG_WARNING(Frontend, "Closing: library gone");
    g_system.reset();
    HKReleaseLibrary();
    LOG_WARNING(Frontend, "Closing: system gone");
""")

# ---- The thread that shows pictures handed in the graphics thread's work ----
# AcquireNextImage waits for the tick of the image's last use. When nothing had been handed in since, that
# tick was still open, and Wait() flushed: from the present thread, in the middle of whatever the
# graphics thread was recording (a crash in CommandChunk::Record under AddressSanitizer). The image itself is
# guarded by its semaphores, so an open tick needs no waiting at all.
swapchain = Path("src/video_core/renderer_vulkan/vk_swapchain.cpp")
edit(swapchain, """    case Settings::FramePacingMode::Target_Auto:
        scheduler.Wait(resource_ticks[image_index]);
        break;""", """    case Settings::FramePacingMode::Target_Auto:
        if (resource_ticks[image_index] < scheduler.CurrentTick()) {
            scheduler.GetMasterSemaphore().Wait(resource_ticks[image_index]);
        }
        break;""")

# ---- Handing over between threads ----
# Each waker held the lock the woken thread needs first, so it woke up only to sleep again; the queue to the
# graphics thread did that for every command, in both directions. Nobody is woken who does not sleep now,
# never under the lock, and whoever waits looks for a moment before going to sleep (hk_wait.h).
Path("src/common/hk_wait.h").write_text((Path(__file__).parent / "hk_wait.h").read_text())
queue = Path("src/common/bounded_threadsafe_queue.h")
edit(queue, '#include <new>\n',
     '#include <new>\n\n#include "common/hk_wait.h"')
edit(queue, '            std::unique_lock lock{producer.cv_mutex};\n            producer.cv.wait(lock, [this, write_index] {\n                return (write_index - consumer.index.load(std::memory_order::acquire)) < Capacity;\n            });',
     '            if ((write_index - consumer.index.load(std::memory_order::acquire)) == Capacity) {\n                std::unique_lock lock{producer.cv_mutex};\n                producer.sleeping.store(true);\n                producer.cv.wait(lock, [this, write_index] {\n                    return (write_index - consumer.index.load()) < Capacity;\n                });\n                producer.sleeping.store(false);\n            }')
edit(queue, '        // Notify the consumer that we have pushed into the queue.\n        std::scoped_lock lock{consumer.cv_mutex};\n        consumer.cv.notify_one();',
     '        // Notify the consumer that we have pushed into the queue, if it sleeps. Not under its lock: it\n        // would wake up only to wait for that.\n        if (consumer.sleeping.load()) {\n            { std::scoped_lock lock{consumer.cv_mutex}; }\n            consumer.cv.notify_one();\n        }')
edit(queue, '            std::unique_lock lock{consumer.cv_mutex};\n            consumer.cv.wait(lock, [this, read_index] {\n                return read_index != producer.index.load(std::memory_order::acquire);\n            });',
     '            if (!patience.Changed(producer.index, read_index)) {\n                std::unique_lock lock{consumer.cv_mutex};\n                consumer.sleeping.store(true);\n                consumer.cv.wait(lock, [this, read_index] {\n                    return read_index != producer.index.load();\n                });\n                consumer.sleeping.store(false);\n            }')
edit(queue, '            std::unique_lock lock{consumer.cv_mutex};\n            consumer.cv.wait(lock, stop_token, [this, read_index] {\n                return read_index != producer.index.load(std::memory_order::acquire);\n            });',
     '            if (!patience.Changed(producer.index, read_index)) {\n                std::unique_lock lock{consumer.cv_mutex};\n                consumer.sleeping.store(true);\n                consumer.cv.wait(lock, stop_token, [this, read_index] {\n                    return read_index != producer.index.load();\n                });\n                consumer.sleeping.store(false);\n            }')
edit(queue, '        // Notify the producer that we have popped off the queue.\n        std::scoped_lock lock{producer.cv_mutex};\n        producer.cv.notify_one();',
     '        // Notify the producer that we have popped off the queue, if it waits for room.\n        if (producer.sleeping.load()) {\n            { std::scoped_lock lock{producer.cv_mutex}; }\n            producer.cv.notify_one();\n        }')
edit(queue, '    std::array<T, Capacity> m_data;\n    alignas(64) struct {\n        std::atomic_size_t index{0};',
     '    std::array<T, Capacity> m_data;\n    alignas(64) struct {\n        std::atomic_size_t index{0};\n        std::atomic_bool sleeping{false};')
edit(queue, '    } producer;\n    alignas(64) struct {\n        std::atomic_size_t index{0};',
     '    } producer;\n    alignas(64) struct {\n        std::atomic_size_t index{0};\n        std::atomic_bool sleeping{false};')
edit(queue, '    } consumer;',
     "    } consumer;\n    HKPatience patience; // the consumer's")
physical = Path("src/core/hle/kernel/physical_core.cpp")
edit(physical, """void PhysicalCore::Idle() {
    std::unique_lock lk{m_guard};
    m_on_interrupt.wait(lk, [this] { return m_is_interrupted; });
}""", """void PhysicalCore::Idle() {
    if (m_patience.Changed(m_is_interrupted, false)) {
        return;
    }
    std::unique_lock lk{m_guard};
    m_is_sleeping = true;
    m_on_interrupt.wait(lk, [this] { return m_is_interrupted.load(); });
    m_is_sleeping = false;
}""")
edit(physical, """void PhysicalCore::Interrupt() {
    // Lock core context.
    std::scoped_lock lk{m_guard};
""", """void PhysicalCore::Interrupt() {
    // Wakes the core once the lock is free again
    struct Waker {
        std::condition_variable* sleeper{};
        ~Waker() {
            if (sleeper) {
                sleeper->notify_one();
            }
        }
    } waker;

    // Lock core context.
    std::scoped_lock lk{m_guard};
""")
edit(physical, """    // Interrupt ourselves.
    m_on_interrupt.notify_one();
""", """    // Interrupt ourselves.
    if (m_is_sleeping) {
        waker.sleeper = &m_on_interrupt;
    }
""")
edit(physical.with_suffix(".h"), "    bool m_is_interrupted{};\n", """    std::atomic<bool> m_is_interrupted{};
    bool m_is_sleeping{};
    Common::HKPatience m_patience; // the core's own thread's
""")
edit(physical.with_suffix(".h"), "namespace Core {\nclass ExclusiveMonitor;", '#include "common/hk_wait.h"\n\nnamespace Core {\nclass ExclusiveMonitor;')
edit(core, "    HKPumpPrompt();\n", """    HKPumpPrompt();
    // Looking for work instead of sleeping costs a little power: not on a hot phone
    Common::hk_look_ns.store(HKHeat() >= 2 ? 6000 : 25000, std::memory_order_relaxed);
""")
edit(core, 'extern "C" void HKProblem(const char*);', '#include "common/hk_wait.h"\nextern "C" int HKHeat();\nextern "C" void HKProblem(const char*);')

# ---- The timer thread stops when it is told to ----
# It was woken first and told to stop after that: a thread that woke up quickly went back to sleep in between,
# and closing the game waited for it for ever.
edit(Path("src/core/core_timing.cpp"), """    paused = true;
    pause_event.Set();
    event.Set();
    if (timer_thread.joinable()) {
        timer_thread.request_stop();
        timer_thread.join();
    }
""", """    paused = true;
    if (timer_thread.joinable()) {
        timer_thread.request_stop();
        pause_event.Set();
        event.Set();
        timer_thread.join();
    }
""")

# ---- A picture before the game has a graphics channel ----
# This pointer had no first value. The first picture came before the first channel now and then, and the
# buffer cache followed whatever the memory held before: a crash while a game starts.
edit(Path("src/video_core/control/channel_state_cache.h"), "    P* channel_state;\n", "    P* channel_state{};\n")

# ---- The caches use the memory there is ----
# Over 384 MiB of buffers, every frame threw out up to 32 that had rested for two seconds, with a full wait
# for the GPU for each one it had written to, whatever the phone had left. Both caches grow into free
# memory now and leave iOS a reserve; saving something the GPU wrote happens once a frame at most.
edit(tex, """    minimum_memory = (pressure ? 96ULL : compact ? 128ULL : 256ULL) << 20;
    expected_memory = (pressure == 2 ? 160ULL : pressure ? 288ULL : compact ? 384ULL : 576ULL) << 20;
    critical_memory = (pressure == 2 ? 288ULL : pressure ? 448ULL : compact ? 640ULL : 960ULL) << 20;
""", """    minimum_memory = (pressure ? 96ULL : compact ? 128ULL : 256ULL) << 20;
    expected_memory = (pressure == 2 ? 160ULL : pressure ? 288ULL : compact ? 384ULL : 576ULL) << 20;
    critical_memory = (pressure == 2 ? 288ULL : pressure ? 448ULL : compact ? 640ULL : 960ULL) << 20;
    if (const u64 left = HKLeft(); !pressure && left > (1536ULL << 20)) {
        const u64 room = left - (1536ULL << 20);
        expected_memory = std::max<u64>(expected_memory, std::min<u64>(total_used_memory + room / 2, 2560ULL << 20));
        critical_memory = std::max<u64>(critical_memory, expected_memory + (384ULL << 20));
        minimum_memory = expected_memory / 2;
    }
""")
edit(buf, """    critical_memory = (pressure == 2 ? 192ULL : pressure ? 320ULL : compact ? 512ULL : 768ULL) << 20;
}""", """    critical_memory = (pressure == 2 ? 192ULL : pressure ? 320ULL : compact ? 512ULL : 768ULL) << 20;
    if (const u64 left = HKLeft(); !pressure && left > (1536ULL << 20)) {
        const u64 room = left - (1536ULL << 20);
        minimum_memory = std::max<u64>(minimum_memory, std::min<u64>(total_used_memory + room / 4, 1024ULL << 20));
        critical_memory = minimum_memory + (384ULL << 20);
    }
}""")
edit(buf, 'extern "C" int HKPressure();', 'extern "C" int HKPressure();\nextern "C" unsigned long long HKLeft();')
edit(buf, """    const u64 ticks_to_destroy = aggressive_gc ? 60 : 120;
    int num_iterations = aggressive_gc ? 64 : 32;
    const auto clean_up = [this, &num_iterations](BufferId buffer_id) {
        if (num_iterations == 0) {
            return true;
        }
        --num_iterations;
        auto& buffer = slot_buffers[buffer_id];
        DownloadBufferMemory(buffer);""", """    const u64 ticks_to_destroy = aggressive_gc ? 60 : HKPressure() ? 120 : 600;
    int num_iterations = aggressive_gc ? 64 : 32;
    int waits = 0;
    const auto clean_up = [this, &num_iterations, &waits](BufferId buffer_id) {
        if (num_iterations == 0) {
            return true;
        }
        --num_iterations;
        auto& buffer = slot_buffers[buffer_id];
        if (HKPressure() < 2 && IsRegionGpuModified(buffer.CpuAddr(), buffer.SizeBytes()) && ++waits > 1) {
            return false;
        }
        DownloadBufferMemory(buffer);""")

# ---- The log says what held up the worst picture ----
edit(stats, "// The graphics can't go on:", """// What the graphics thread waited for, in microseconds, and the longest picture of the last report
inline thread_local bool hk_graphics_thread = false;
inline std::atomic<std::uint64_t> hk_shader_us{0}, hk_gpu_us{0};
struct HKWaiting {
    std::atomic<std::uint64_t>& sum;
    std::chrono::steady_clock::time_point since = std::chrono::steady_clock::now();
    ~HKWaiting() {
        if (hk_graphics_thread) {
            const auto spent = std::chrono::steady_clock::now() - since;
            sum += static_cast<std::uint64_t>(std::chrono::duration_cast<std::chrono::microseconds>(spent).count());
        }
    }
};
struct HKLongest {
    std::chrono::steady_clock::time_point last{};
    std::uint64_t shader = 0, gpu = 0; // the sums at the picture before
    double ms = 0, shader_ms = 0, gpu_ms = 0;
    unsigned over_50 = 0;
    void Picture() {
        const auto now = std::chrono::steady_clock::now();
        const std::uint64_t s = hk_shader_us, g = hk_gpu_us;
        const double took = std::chrono::duration<double, std::milli>(now - last).count();
        if (last.time_since_epoch().count() != 0) {
            over_50 += took > 50.0;
            if (took > ms) {
                ms = took;
                shader_ms = static_cast<double>(s - shader) / 1000.0;
                gpu_ms = static_cast<double>(g - gpu) / 1000.0;
            }
        }
        last = now;
        shader = s;
        gpu = g;
    }
};
// The graphics can't go on:""")
text = gpu_thread.read_text()
at = text.index('Common::SetCurrentThreadPriority(')
gpu_thread.write_text(text[:at] + "Common::hk_graphics_thread = true;\n    " + text[at:])
edit(master, """    while (!Common::hk_failed && !semaphore.Wait(tick, 100'000'000)) {""", """    const Common::HKWaiting waiting{Common::hk_gpu_us};
    while (!Common::hk_failed && !semaphore.Wait(tick, 100'000'000)) {""")
pipes = Path("src/video_core/renderer_vulkan/vk_pipeline_cache.cpp")
edit(pipes, """        ++Common::hk_built_waiting;
        pipeline = CreateGraphicsPipeline();
    } else if (!pipeline) {""", """        ++Common::hk_built_waiting;
        const Common::HKWaiting waiting{Common::hk_shader_us};
        pipeline = CreateGraphicsPipeline();
    } else if (!pipeline) {""")
edit(pipes, """        // Needed now after all: a moment for the worker that has it, then made here
""", """        // Needed now after all: a moment for the worker that has it, then made here
        const Common::HKWaiting waiting{Common::hk_shader_us};
""")
edit(tex, "    if (frame_tick % 300 == 299 && (frame_tick < 1800 || frame_tick % 900 == 899)) {\n", """    hk_longest.Picture();
    if (frame_tick % 300 == 299 && (frame_tick < 1800 || frame_tick % 900 == 899)) {
        LOG_WARNING(Render_Vulkan,
                    "Hinoki stalls: longest picture {:.0f} ms, of it {:.0f} ms for shaders and {:.0f} ms for the GPU; "
                    "{} pictures took over 50 ms",
                    hk_longest.ms, hk_longest.shader_ms, hk_longest.gpu_ms, hk_longest.over_50);
        const auto last = hk_longest.last;
        hk_longest = {};
        hk_longest.last = last;
        hk_longest.shader = Common::hk_shader_us;
        hk_longest.gpu = Common::hk_gpu_us;
""")
edit(Path("src/video_core/texture_cache/texture_cache_base.h"), "    u64 total_used_memory = 0;", "    u64 total_used_memory = 0;\n    Common::HKLongest hk_longest;")
base = Path("src/video_core/texture_cache/texture_cache_base.h")
text = base.read_text()
at = text.index('#include "common/')
base.write_text(text[:at] + '#include "common/hinoki_stats.h"\n' + text[at:])

# ---- The controllers are set up by one thread at a time ----
# At the start of a game the app and the Switch's own controller service both do it, each on a thread of its
# own, and freed each other's devices now and then: a crash while a game starts. The service's thread can go
# on on another core, so this is a flag and not a mutex, which only its own thread may unlock.
hid_core = Path("src/hid_core/hid_core.cpp")
edit(hid_core, "void HIDCore::ReloadInputDevices() {\n", """namespace {
std::atomic_flag setting_up;
struct OneAtATime {
    OneAtATime() {
        while (setting_up.test_and_set(std::memory_order_acquire)) {
            std::this_thread::sleep_for(std::chrono::microseconds(200));
        }
    }
    ~OneAtATime() {
        setting_up.clear(std::memory_order_release);
    }
};
} // namespace

void HIDCore::ReloadInputDevices() {
    const OneAtATime turn;
""")
edit(hid_core, "void HIDCore::UnloadInputDevices() {\n", "void HIDCore::UnloadInputDevices() {\n    const OneAtATime turn;\n")
text = hid_core.read_text()
at = text.index("#include ")
hid_core.write_text(text[:at] + "#include <atomic>\n#include <chrono>\n#include <thread>\n" + text[at:])

# ---- Pictures that never come back ----
# If the app's display kept every picture for good, the game went on behind a still picture. The core shows
# the pictures itself then.
vk_renderer = Path("src/video_core/renderer_vulkan/renderer_vulkan.cpp")
edit(vk_renderer, """        // Every picture is still on its way to the screen: this one is not needed
        scheduler.Flush();
        return true;
    }
""", """        // Every picture is still on its way to the screen: this one is not needed
        const auto now = std::chrono::steady_clock::now();
        if (bridge_missed++ == 0) bridge_missed_since = now;
        if (bridge_missed > 60 && now - bridge_missed_since > std::chrono::seconds(3)) {
            LOG_ERROR(Render_Vulkan, "The app's display gives no picture back: the core shows the pictures");
            bridge_failed = true;
            HKGiveUp();
        }
        scheduler.Flush();
        return true;
    }
    bridge_missed = 0;
""")
edit(vk_renderer.with_suffix(".h"), "    Frame bridge_frames[6]{};", "    Frame bridge_frames[6]{};\n    unsigned bridge_missed = 0;\n    std::chrono::steady_clock::time_point bridge_missed_since{};")
text = vk_renderer.with_suffix(".h").read_text()
at = text.index("#include <")
vk_renderer.with_suffix(".h").write_text(text[:at] + "#include <chrono>\n" + text[at:])

# ---- Taking the graphics apart ----
# Waiting for the GPU is not enough: commands could still wait in front of it, for the worker that submits
# them, and pictures for the thread that shows them. Both went on while everything they use was deleted (a
# crash about once in 25 closed games on a Mac). First the worker, then the pictures, then the GPU.
edit(vk_renderer, """    scheduler.RegisterOnSubmit([] {});
    void(device.GetLogical().WaitIdle());
""", """    scheduler.RegisterOnSubmit([] {});
    try {
        scheduler.WaitWorker();
        present_manager.WaitPresent();
        scheduler.Finish();
        scheduler.WaitWorker();
    } catch (const std::exception& e) {
        LOG_ERROR(Render_Vulkan, "The last pictures were not finished: {}", e.what());
    }
    void(device.GetLogical().WaitIdle());
""")
# The same when a swapchain is replaced: MoltenVK still calls back for a picture it was given
edit(swapchain, """    Destroy();

    CreateSwapchain(capabilities);""", """    if (swapchain) {
        const std::scoped_lock lock{scheduler.submit_mutex};
        void(device.GetLogical().WaitIdle());
    }
    Destroy();

    CreateSwapchain(capabilities);""")

# ---- Never more than five frames ahead of the GPU ----
# Deleted images and buffers live for 8 more frames, and the lists of what a draw uses are a ring of 8 frames.
# Today the pictures for the display keep to that, because drawing one waits for the sixth before it. This
# holds it for every way of showing pictures, also when one is left out.
rasterizer_cpp = Path("src/video_core/renderer_vulkan/vk_rasterizer.cpp")
edit(rasterizer_cpp, "void RasterizerVulkan::TickFrame() {\n", """void RasterizerVulkan::TickFrame() {
    // (everything up to here was handed in with the tick before the current one)
    u64& oldest = hk_frame_ticks[hk_frame++ % hk_frame_ticks.size()];
    scheduler.GetMasterSemaphore().Wait(oldest);
    oldest = scheduler.CurrentTick() - 1;
""")
edit(rasterizer_cpp.with_suffix(".h"), "    Scheduler& scheduler;\n\n    StagingBufferPool staging_pool;\n", """    Scheduler& scheduler;
    std::array<u64, 5> hk_frame_ticks{}; // the GPU's ticks of the last frames
    size_t hk_frame = 0;

    StagingBufferPool staging_pool;
""")
# This buffer was deleted at once, whether the GPU still read it or not
edit(buf, "            slot_buffers.erase(inline_buffer_id);\n", """            delayed_destruction_ring.Push(std::move(slot_buffers[inline_buffer_id]));
            slot_buffers.erase(inline_buffer_id);
""")
# The worker's waiting for shaders is waiting too
edit(Path("src/video_core/renderer_vulkan/vk_graphics_pipeline.cpp"), """            std::unique_lock lock{build_mutex};
            build_condvar.wait(lock, [this] { return is_built.load(std::memory_order::relaxed); });
""", """            const auto since = std::chrono::steady_clock::now();
            std::unique_lock lock{build_mutex};
            build_condvar.wait(lock, [this] { return is_built.load(std::memory_order::relaxed); });
            Common::hk_shader_us += static_cast<u64>(std::chrono::duration_cast<std::chrono::microseconds>(
                                                         std::chrono::steady_clock::now() - since).count());
""")
text = Path("src/video_core/renderer_vulkan/vk_graphics_pipeline.cpp").read_text()
at = text.index('#include "')
Path("src/video_core/renderer_vulkan/vk_graphics_pipeline.cpp").write_text(
    text[:at] + '#include <chrono>\n#include "common/hinoki_stats.h"\n' + text[at:])

# ---- Known shaders load on more threads ----
# Three threads made them, as few as during a game, while nothing else ran: half a minute for Wonder. (They
# also end before what they write to does, when loading is broken off.)
pipelines_cpp = Path("src/video_core/renderer_vulkan/vk_pipeline_cache.cpp")
text = pipelines_cpp.read_text()
start = text.index("void PipelineCache::LoadDiskResources(")
end = text.index("\n}\n", start)
body = text[start:end]
for before, after, count in (
    ("    if (device.IsKhrPipelineExecutablePropertiesEnabled()) {\n", """    const size_t threads = HKCompact() ? 3 : std::clamp<size_t>(std::thread::hardware_concurrency(), 4, 7) - 1;
    Common::ThreadWorker loaders(device.HasBrokenParallelShaderCompiling() ? 1 : threads, "VkPipelineLoader");
    const auto since = std::chrono::steady_clock::now();

    if (device.IsKhrPipelineExecutablePropertiesEnabled()) {
""", 1),
    ("        workers.QueueWork(", "        loaders.QueueWork(", 2),
    ("    workers.WaitForRequests(stop_loading);\n", """    loaders.WaitForRequests(stop_loading);
    LOG_WARNING(Render_Vulkan, "Hinoki shaders: {} known ones loaded in {:.1f} s on {} threads", state.total,
                std::chrono::duration<double>(std::chrono::steady_clock::now() - since).count(), threads);
""", 1),
):
    assert body.count(before) == count, before
    body = body.replace(before, after)
pipelines_cpp.write_text('extern "C" bool HKCompact();\n' + text[:start] + body + text[end:])

# The last hand-in marks what a channel has to set again, and the channels are gone by then
edit(Path("src/video_core/renderer_vulkan/vk_state_tracker.h"), "    void InvalidateCommandBufferState() {", """    void HKForgetChannel() {
        flags = &default_flags;
    }

    void InvalidateCommandBufferState() {""")
edit(vk_renderer, "    scheduler.RegisterOnSubmit([] {});\n    try {\n", "    scheduler.RegisterOnSubmit([] {});\n    state_tracker.HKForgetChannel();\n    try {\n")

# ---- Only the graphics thread writes graphics commands ----
# When a game freed memory, the game's own thread deleted the images in it, and with them wrote a clear that
# was still to come into the block of commands the graphics thread was filling, and ended its render pass.
# Draws got the lists of other draws: MoltenVK took a number for an image (Mario Kart 8, in a race) or
# something else for a buffer (Mario Wonder). The game's thread notes the images now, and the graphics thread
# deletes them before the next commands of the game.
edit(tex, """        Image& image = slot_images[id];
        if (True(image.flags & ImageFlagBits::Tracked)) {
            UntrackImage(image, id);
        }
        UnregisterImage(id);
        DeleteImage(id);
    }
}
""", """        Image& image = slot_images[id];
        if (True(image.flags & ImageFlagBits::Tracked)) {
            UntrackImage(image, id);
        }
        if (!Common::hk_graphics_thread) {
            image.flags |= ImageFlagBits::CpuModified;
            if (std::ranges::find(hk_unmapped, id) == hk_unmapped.end()) {
                hk_unmapped.push_back(id);
            }
            hk_has_unmapped = true;
            continue;
        }
        UnregisterImage(id);
        DeleteImage(id);
    }
}

template <class P>
void TextureCache<P>::HKDeleteUnmapped() {
    hk_has_unmapped = false;
    while (!hk_unmapped.empty()) {
        const ImageId id = hk_unmapped.back();
        hk_unmapped.pop_back();
        Image& image = slot_images[id];
        if (True(image.flags & ImageFlagBits::Tracked)) {
            UntrackImage(image, id);
        }
        UnregisterImage(id);
        DeleteImage(id);
    }
}
""")
edit(tex, """void TextureCache<P>::DeleteImage(ImageId image_id, bool immediate_delete) {
""", """void TextureCache<P>::DeleteImage(ImageId image_id, bool immediate_delete) {
    std::erase(hk_unmapped, image_id); // (its number goes to another image)
""")
edit(base, "    void UnmapMemory(DAddr cpu_addr, size_t size);\n", """    void UnmapMemory(DAddr cpu_addr, size_t size);

    /// Deletes the images of memory that another thread has unmapped
    void HKDeleteUnmapped();
    std::atomic<bool> hk_has_unmapped{false};
""")
edit(base, "    Common::HKLongest hk_longest;", "    Common::HKLongest hk_longest;\n    std::vector<ImageId> hk_unmapped;")
edit(Path("src/video_core/rasterizer_interface.h"), "    virtual void TickFrame() = 0;\n", """    virtual void TickFrame() = 0;

    /// Before the graphics thread works on more of the game's commands
    virtual void HKBeforeCommands() {}
""")
edit(rasterizer_cpp.with_suffix(".h"), "    void TickFrame() override;\n", "    void TickFrame() override;\n    void HKBeforeCommands() override;\n")
edit(rasterizer_cpp, "void RasterizerVulkan::TickFrame() {\n", """void RasterizerVulkan::HKBeforeCommands() {
    if (texture_cache.hk_has_unmapped) {
        std::scoped_lock lock{texture_cache.mutex};
        texture_cache.HKDeleteUnmapped();
    }
}

void RasterizerVulkan::TickFrame() {
    HKBeforeCommands();
""")
edit(Path("src/video_core/gpu_thread.cpp"), "                scheduler.Push(system.GPU(), submit_list->channel, std::move(submit_list->entries));", """                rasterizer->HKBeforeCommands();
                scheduler.Push(system.GPU(), submit_list->channel, std::move(submit_list->entries));""")


# ---- The processor of 64-bit games (direct_jit.h) ----
# Dynarmic translates each short run of the game's code and loads and stores the game's registers around it. The
# Switch and the phone have the same instruction set: this core copies the instructions and only writes memory
# accesses, jumps and system instructions anew.
direct = Path("src/core/arm/direct")
direct.mkdir(exist_ok=True)
for name in ["direct_jit.h", "direct_jit.cpp", "arm_direct_64.h", "arm_direct_64.cpp"]:
    (direct / name).write_bytes((Path(__file__).parent / name).read_bytes())
edit(Path("src/core/CMakeLists.txt"), "        arm/dynarmic/arm_dynarmic.h\n", """        arm/direct/arm_direct_64.cpp
        arm/direct/arm_direct_64.h
        arm/direct/direct_jit.cpp
        arm/direct/direct_jit.h
        arm/dynarmic/arm_dynarmic.h
""")
edit(stats, "// Microseconds since the last line in the log\n", """// The game's 64-bit code runs almost as it is (the setting), and what that did since the last line in the log
inline std::atomic<bool> hk_direct_cpu{true};
inline std::atomic<std::uint64_t> hk_cpu_compiled{0}, hk_cpu_clears{0}, hk_cpu_slow{0}, hk_cpu_gpu_pages{0}, hk_cpu_clock{0};
// Microseconds since the last line in the log
""")
process = Path("src/core/hle/kernel/k_process.cpp")
edit(process, '#include "core/arm/dynarmic/arm_dynarmic_64.h"\n', '#include "core/arm/direct/arm_direct_64.h"\n#include "core/arm/dynarmic/arm_dynarmic_64.h"\n')
edit(process, """        for (size_t i = 0; i < Core::Hardware::NUM_CPU_CORES; i++) {
            m_arm_interfaces[i] = std::make_unique<Core::ArmDynarmic64>(""", """        for (size_t i = 0; i < Core::Hardware::NUM_CPU_CORES; i++) {
            m_arm_interfaces[i] = Core::MakeArmDirect64(kernel.System(), this, i);
            if (m_arm_interfaces[i]) continue;
            m_arm_interfaces[i] = std::make_unique<Core::ArmDynarmic64>(""")
edit(core, '    Settings::values.async_presentation.SetValue(ReadBoolOption("eden_present", true));', '''    Settings::values.async_presentation.SetValue(ReadBoolOption("eden_present", true));
    // One switch for the player (Compatibility mode, also the safe start after a crash): the processor cores that have
    // been around the longest, with exact float settings. Without it each game gets the fastest one for it.
    const bool compatible = ReadBoolOption("eden_compat", false) || std::getenv("HK_OLD_CPU");
    Common::hk_direct_cpu = !compatible;
    Settings::values.cpu_accuracy.SetValue(compatible ? Settings::CpuAccuracy::Accurate : Settings::CpuAccuracy::Auto);
    if (compatible) LOG_WARNING(Frontend, "Hinoki cpu: Compatibility mode");''')
edit(bridge, '''        if (!strcmp(key, "eden_speed_limit") || ''', '''        if (!strcmp(key, "eden_compat")) return [HKOption(@"eden_compat") boolValue] ? "Enabled" : "Disabled";
        if (!strcmp(key, "eden_speed_limit") || ''')

# An entry of the page table is now the plain distance between the host's address and the game's, with the kind of
# page in the top byte, which the processor ignores in addresses. Compiled code uses entries as they are.
table = Path("src/common/page_table.h")
edit(table, """            Data(bool marked_, PageType type_, u16 block_, u64 page_)
                : marked(static_cast<u64>(marked_)       & 0b1)
                , type(static_cast<u64>(type_)           & ((1ULL << 2) - 1))
                , block(static_cast<u64>(block_)         & ((1ULL << 9) - 1))
                , page((page_ >> 12)                     & ((1ULL << 45) - 1))
                , block2((static_cast<u64>(block_) >> 9) & ((1ULL << 7) - 1)) {}
            u64 marked : 1;
            u64 type   : 2;
            u64 block  : 9;
            u64 page   : 45; // 44 bits of actual data (64 - page offset (12) - reserved (8)) + a sign bit
            u64 block2 : 7;
""", """            Data(bool marked_, PageType type_, u64 page_)
                : page(page_ & ((1ULL << 56) - 1))
                , type(static_cast<u64>(type_) & 0b11)
                , unused(0)
                , marked(marked_ ? 1 : 0) {}
            u64 page   : 56;
            u64 type   : 2;
            u64 unused : 5;
            u64 marked : 1;
""")
edit(table, "    static constexpr u64 SIGN_BIT = 45 + 12; // 44 bits of data + page offset", "    static constexpr u64 SIGN_BIT = 55;\n    static constexpr u8 MARKED_BIT = 63;\n    /// Entries before the first one, for the jump tables of the processor cores\n    static constexpr std::size_t FRONT = 4 << 18;")
edit(table, """        /// Returns the block identifier.
        [[nodiscard]] u16 Block() const noexcept {
            return ExtractBlock(std::bit_cast<Data>(data_raw.load(std::memory_order_relaxed)));
        }

""", "")
edit(table, """        [[nodiscard]] std::tuple<uintptr_t, PageType, u16> PointerTypeBlock(bool ignore_marked = false) const noexcept {
            const auto non_atomic_raw = std::bit_cast<Data>(data_raw.load(std::memory_order_relaxed));
            return {ExtractPointer(non_atomic_raw, ignore_marked), static_cast<PageType>(non_atomic_raw.type), ExtractBlock(non_atomic_raw)};""",
"""        [[nodiscard]] std::tuple<uintptr_t, PageType> PointerType(bool ignore_marked = false) const noexcept {
            const auto non_atomic_raw = std::bit_cast<Data>(data_raw.load(std::memory_order_relaxed));
            return {ExtractPointer(non_atomic_raw, ignore_marked), static_cast<PageType>(non_atomic_raw.type)};""")
edit(table, """        constexpr void Store(bool marked, PageType type, u16 block, uintptr_t pointer) noexcept {
            data_raw.store(std::bit_cast<u64>(Data{marked, type, block, pointer}));""", """        constexpr void Store(bool marked, PageType type, uintptr_t pointer) noexcept {
            data_raw.store(std::bit_cast<u64>(Data{marked, type, pointer}));""")
edit(table, "            data_raw.fetch_or(0b111);", "            data_raw.fetch_or(1ULL << MARKED_BIT | 0b11ULL << 56);")
edit(table, """        constexpr void MarkDebug(u64 ptr, u16 block) noexcept {
            Store(true, PageType::DebugMemory, block, ptr);""", """        constexpr void MarkDebug(u64 ptr) noexcept {
            Store(true, PageType::DebugMemory, ptr);""")
edit(table, """                // shift raw.page's fake sign bit to the actual sign bit, then sign extend
                : ((s64)(raw.page << (64 - 44))) >> (64 - 44 - 12);
        }

        [[nodiscard]] static u16 ExtractBlock(Data raw) noexcept {
            return static_cast<u16>(raw.block | (raw.block2 << 9));
        }""", """                : static_cast<uintptr_t>(static_cast<s64>(u64{raw.page} << 8) >> 8);
        }""")
edit(Path("src/common/page_table.cpp"), "    entries.ResizeAndClear(num_page_table_entries);", "    entries.ResizeAndClear(num_page_table_entries, FRONT);")
large = Path("src/common/sparse_large_vector.h")
edit(large, """    ~SparseLargeVector() noexcept {
        FreeMemoryPages(base_ptr, alloc_size);
    }""", """    ~SparseLargeVector() noexcept {
        Free();
    }""")
edit(large, """    void ResizeAndClear(std::size_t count) noexcept {
        if (auto const new_size = count * sizeof(T); new_size != alloc_size) {
            FreeMemoryPages(base_ptr, alloc_size);
            alloc_size = new_size;
            base_ptr = static_cast<T*>(AllocateMemoryPages(alloc_size));
""", """    /// front_: more elements before the first one, which can always be written
    void ResizeAndClear(std::size_t count, std::size_t front_ = 0) noexcept {
        if (auto const new_size = count * sizeof(T); new_size != alloc_size || front_ != front) {
            Free();
            alloc_size = new_size;
            front = front_;
            void* const memory = AllocateMemoryPages(alloc_size + front * sizeof(T));
#ifndef _WIN32
            if (front) mprotect(memory, front * sizeof(T), PROT_READ | PROT_WRITE);
#endif
            base_ptr = static_cast<T*>(memory) + front;
""")
edit(large, "    std::size_t alloc_size{};\n", """    void Free() noexcept {
        if (base_ptr) FreeMemoryPages(base_ptr - front, alloc_size + front * sizeof(T));
        base_ptr = nullptr;
    }

    std::size_t alloc_size{};
    std::size_t front{};
""")
# (the index was divided once more: pages at the start of a region could keep what they had)
edit(large, "        if (IsCommittedPage(start / sizeof(T))) {", "        if (IsCommittedPage(start)) {")
memory_cpp = Path("src/core/memory.cpp")
text = memory_cpp.read_text()
for a, b, n in [
    ("const auto [pointer, type, _] = current_page_table->entries.GetUnchecked(page_index).PointerTypeBlock();",
     "const auto [pointer, type] = current_page_table->entries.GetUnchecked(page_index).PointerType();", 1),
    ("const auto [pointer, type, block] = entry.PointerTypeBlock(true);", "const auto [pointer, type] = entry.PointerType(true);", 1),
    ("entry.MarkDebug(pointer, block);", "entry.MarkDebug(pointer);", 1),
    ("entry.Store(false, Common::PageType::Memory, block, pointer);", "entry.Store(false, Common::PageType::Memory, pointer);", 1),
    ("auto [ptr, _, block] = entry.PointerTypeBlock(true); ptr == 0", "auto [ptr, _] = entry.PointerType(true); ptr == 0", 1),
    ("entry.Store(false, Common::PageType::Unmapped, block, 0);", "entry.Store(false, Common::PageType::Unmapped, 0);", 1),
    ("entry.Store(false, Common::PageType::Memory, block, ptr);", "entry.Store(false, Common::PageType::Memory, ptr);", 1),
    ("entry.Store(false, type, current_block, host_ptr);", "entry.Store(false, type, host_ptr);", 1),
    ("            auto current_block = block_count.fetch_add(1, std::memory_order_relaxed);\n            ASSERT(current_block != 65535);\n\n", "", 1),
    ("    std::atomic<u16> block_count = 0;\n", "", 1),
    ("const auto [pointer, type, _] = page_table.entries[page].PointerTypeBlock();", "const auto [pointer, type] = page_table.entries[page].PointerType();", 1),
    ("        return (current_page_table->entries[addr >> YUZU_PAGEBITS].Block() == current_page_table->entries[(addr + size) >> YUZU_PAGEBITS].Block()) ? GetPointerSilent(addr) : nullptr;",
     "        return HKContiguous(addr, size) ? GetPointerSilent(addr) : nullptr;", 2),
    ("    [[nodiscard]] inline const u8* GetSpan(const VAddr addr", """    /// Every page of the range lies at the same distance from the host's memory, so the range is one piece there too
    [[nodiscard]] bool HKContiguous(const VAddr addr, const std::size_t size) const noexcept {
        if (!AddressSpaceContains(*current_page_table, addr, size)) return false;
        const u64 first = addr >> YUZU_PAGEBITS, last = (addr + (size ? size - 1 : 0)) >> YUZU_PAGEBITS;
        const auto distance = current_page_table->entries[first].Pointer(true);
        for (u64 page = first + 1; page <= last; page++) {
            if (current_page_table->entries[page].Pointer(true) != distance) return false;
        }
        return true;
    }
    [[nodiscard]] inline const u8* GetSpan(const VAddr addr""", 1),
]:
    assert text.count(a) == n, (n, a)
    text = text.replace(a, b)
memory_cpp.write_text(text)
for bits in [32, 64]:
    arm = Path(f"src/core/arm/dynarmic/arm_dynarmic_{bits}.cpp")
    edit(arm, "        config.page_table_pointer_mask = Common::PageTable::ATTRIBUTE_MASK;\n        config.page_table_marked_bit = 0;", """#if defined(__aarch64__)
        config.page_table_pointer_mask = 0; // (the top byte is ignored)
#else
        config.page_table_pointer_mask = Common::PageTable::ATTRIBUTE_MASK;
#endif
        config.page_table_marked_bit = Common::PageTable::MARKED_BIT;""")
    text = arm.read_text()
    a = text.index("        if (reinterpret_cast<u64>(m_system.DeviceMemory().buffer.BackingBasePointer()")
    b = text.index("    // Multi-process state", a)
    assert "page_table_sign_extension = Common::PageTable::SIGN_BIT;" in text[a:b]
    text = text[:a] + "#if !defined(__aarch64__)\n" + text[a:b].rstrip().removesuffix("}").rstrip() + "\n#endif\n    }\n\n" + text[b:]
    arm.write_text(text)
# Cheats write the same code again many times a second: only a change makes it be read again
edit(Path("src/core/memory/cheat_engine.cpp"), "    if (process->GetMemory().WriteBlock(address, data, size)) {", """    std::array<u8, 16> before{};
    if (size <= before.size() && process->GetMemory().ReadBlockUnsafe(address, before.data(), size) &&
        std::memcmp(before.data(), data, size) == 0) {
        return;
    }
    if (process->GetMemory().WriteBlock(address, data, size)) {""")
edit(tex, """        const double frames = static_cast<double>(frame_tick - hk_last_line);
        hk_last_line = frame_tick;
""", """        const double frames = static_cast<double>(frame_tick - hk_last_line);
        hk_last_line = frame_tick;
        if (const u64 made = Common::hk_cpu_compiled.exchange(0), slow = Common::hk_cpu_slow.exchange(0); made || slow) {
            LOG_WARNING(Render_Vulkan,
                        "Hinoki cpu: {} pieces of code made, all dropped {} times; per picture {:.0f} slow accesses, of "
                        "them {:.0f} to memory the GPU uses and {:.0f} to the clock",
                        made, Common::hk_cpu_clears.exchange(0), static_cast<double>(slow) / frames,
                        static_cast<double>(Common::hk_cpu_gpu_pages.exchange(0)) / frames,
                        static_cast<double>(Common::hk_cpu_clock.exchange(0)) / frames);
        }
""")

# ---- The processor of 32-bit games (Dynarmic) ----
# 1. The sticky flags of float instructions (FPSR). They were set to zero before the first float instruction and
#    read back before every access to memory and at the end of every block. Both wait until the processor has
#    finished everything before them: a loop with floats and memory took 20 times as long as the same code itself.
#    The processor collects them by itself: they are set to zero when the game's code is entered, and added to
#    what the game has when it is left or asks for them.
arm = Path("src/dynarmic/src/dynarmic/backend/arm64")
edit(arm/"fpsr_manager.cpp", """    if (!fpsr_loaded)
        return;

    code.LDR(Wscratch0, Xstate, state_fpsr_offset);
    code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
    code.ORR(Wscratch0, Wscratch0, Wscratch1);
    code.STR(Wscratch0, Xstate, state_fpsr_offset);

    fpsr_loaded = false;
""", "")
edit(arm/"fpsr_manager.cpp", """    if (fpsr_loaded)
        return;

    code.MSR(oaknut::SystemReg::FPSR, XZR);

    fpsr_loaded = true;
""", "")
edit(arm/"fpsr_manager.cpp", """    if (fpsr_loaded) {
        code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
        code.ORR(dest, dest, Wscratch1);
    }
}
""", """    code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
    code.ORR(dest, dest, Wscratch1);
}

void FpsrManager::Overwrite() {
    code.MSR(oaknut::SystemReg::FPSR, XZR);
}
""")
edit(arm/"fpsr_manager.h", "    void Overwrite() { fpsr_loaded = false; }\n", "    void Overwrite();\n")
edit(arm/"fpsr_manager.h", "    bool fpsr_loaded = false;\n", "")
edit(arm/"emit_arm64_a32.cpp", """    code.ORR(Wscratch0, Wscratch0, Wscratch1);
    code.ORR(Wfpscr, Wfpscr, Wscratch0);
""", """    code.ORR(Wscratch0, Wscratch0, Wscratch1);
    code.ORR(Wfpscr, Wfpscr, Wscratch0);
    code.MRS(Xscratch0, oaknut::SystemReg::FPSR);
    code.ORR(Wfpscr, Wfpscr, Wscratch0);
""")
for bits in ["32", "64"]:
    space = arm/f"a{bits}_address_space.cpp"
    text = space.read_text()
    enter = "        code.MSR(oaknut::SystemReg::FPCR, Xscratch0);\n\n        code.LDAR(Wscratch0, Xhalt);\n"
    if text.count(enter) != 1:
        enter = enter.replace("LDAR", "LDR")
    assert text.count(enter) == 1
    text = text.replace(enter, enter.replace("Xscratch0);\n", "Xscratch0);\n        code.MSR(oaknut::SystemReg::FPSR, XZR);\n", 1))
    step = "        code.MSR(oaknut::SystemReg::FPCR, Xscratch0);\n\n        oaknut::Label step_hr_loop;\n"
    assert text.count(step) == 1
    text = text.replace(step, step.replace("Xscratch0);\n", "Xscratch0);\n        code.MSR(oaknut::SystemReg::FPSR, XZR);\n", 1))
    leave = "        code.LDR(Wscratch0, SP, offsetof(StackLayout, save_host_fpcr));\n"
    assert text.count(leave) == 1
    text = text.replace(leave, f"""        code.LDR(Wscratch0, Xstate, offsetof(A{bits}JitState, fpsr));
        code.MRS(Xscratch1, oaknut::SystemReg::FPSR);
        code.ORR(Wscratch0, Wscratch0, Wscratch1);
        code.STR(Wscratch0, Xstate, offsetof(A{bits}JitState, fpsr));

""" + leave)
    # 2. The check for the end of a page used the flags, so the game's flags were taken out of the processor before every
    #    access and put back after it. It does not need them; only the way through C++ has to keep them.
    push, pop = "    ABI_PushRegisters(code, save_regs, 0);\n", "    ABI_PopRegisters(code, save_regs, 0);\n"
    assert text.count(push) == text.count(pop) == (2 if bits == "32" else 4)
    text = text.replace(push, "    ABI_PushRegisters(code, save_regs, 16);\n    code.MRS(X3, oaknut::SystemReg::NZCV);\n    code.STR(X3, SP);\n")
    text = text.replace(pop, "    code.LDR(X3, SP);\n    code.MSR(oaknut::SystemReg::NZCV, X3);\n    ABI_PopRegisters(code, save_regs, 16);\n")
    space.write_text(text)
mem64 = arm/"emit_arm64_memory.cpp"
edit(mem64, """        // If (addr & page_table_const_mask) > page_table_const_size - byte_size, use fallback.
        code.AND(Xscratch0, Xaddr, page_table_const_mask);
        code.CMP(Xscratch0, page_table_const_size - bitsize / 8);
        code.B(HI, *fallback);
""", """        // Does the last byte lie in another page than the first? (without the flags: they are the game's)
        oaknut::Label within;
        code.ADD(Xscratch0, Xaddr, bitsize / 8 - 1);
        code.EOR(Xscratch0, Xscratch0, Xaddr);
        code.TBZ(Xscratch0, page_table_const_bits, within);
        code.B(*fallback);
        code.l(within);
""")
text = mem64.read_text()
spill = "    ctx.fpsr.Spill();\n    ctx.reg_alloc.SpillFlags();\n"
a = text.index("void InlinePageTableEmitReadMemory("); b = text.index("ShouldFastmem(EmitContext& ctx", a)
assert text[a:b].count(spill) == 2
text = text[:a] + text[a:b].replace(spill, """    ctx.fpsr.Spill();
    if (!ctx.conf.only_detect_misalignment_via_page_table_on_page_boundary || !ctx.conf.silently_mirror_page_table ||
        ctx.conf.check_halt_on_memory_access) {
        ctx.reg_alloc.SpillFlags();
    }
""") + text[b:]
mem64.write_text(text)
# 3. Jumps through a register (virtual calls, function pointers, returns the return stack does not know): the table
#    64-bit games have had for a while. These went through a search in C++, each one.
space = arm/"a32_address_space.cpp"
edit(space, """        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.MOV(X2, SP);
        code.LDR(Xscratch0, l_addr);
""", """        // The same value as A32JitState::GetLocationDescriptor, then FastIndex of it
        oaknut::Label l_slow, l_table;
        static_assert(offsetof(A32JitState, regs) + 16 * sizeof(u32) == offsetof(A32JitState, upper_location_descriptor));
        code.LDUR(X0, Xstate, offsetof(A32JitState, regs) + 15 * sizeof(u32));
        code.UBFX(X2, X0, 2, FastBits);
        code.UBFX(X3, X0, 16, FastBits);
        code.EOR(X2, X2, X3);
        code.LDR(X3, l_table);
        code.ADD(X2, X3, X2, LSL, 4);
        code.LDP(X4, X5, X2);
        code.CMP(X4, X0);
        code.B(NE, l_slow);
        code.BR(X5);
        code.l(l_slow);
        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.MOV(X2, SP);
        code.LDR(Xscratch0, l_addr);
""")
edit(space, """        code.l(l_addr);
        code.dx(std::bit_cast<u64>(Common::FptrCast(fn)));
    }

    prelude_info.return_from_run_code""", """        code.l(l_addr);
        code.dx(std::bit_cast<u64>(Common::FptrCast(fn)));
        code.l(l_table);
        code.dx(std::bit_cast<u64>(fast_table.get()));
    }

    prelude_info.return_from_run_code""")
edit(space, """    using namespace oaknut::util;

    UnprotectCodeMemory();
""", """    using namespace oaknut::util;

    fast_table = std::make_unique<FastEntry[]>(std::size_t{1} << FastBits);
    std::fill_n(fast_table.get(), std::size_t{1} << FastBits, FastEntry{~u64{0}, nullptr});

    UnprotectCodeMemory();
""")
# (making new code uses floats itself: what they leave behind is not the game's)
for bits in ["32", "64"]:
    edit(arm/f"a{bits}_address_space.cpp", """        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.MOV(X2, SP);
        code.LDR(Xscratch0, l_addr);
        code.BLR(Xscratch0);
""", f"""        code.LDR(W0, Xstate, offsetof(A{bits}JitState, fpsr));
        code.MRS(X1, oaknut::SystemReg::FPSR);
        code.ORR(W0, W0, W1);
        code.STR(W0, Xstate, offsetof(A{bits}JitState, fpsr));
        code.LDR(X0, l_this);
        code.MOV(X1, Xstate);
        code.MOV(X2, SP);
        code.LDR(Xscratch0, l_addr);
        code.BLR(Xscratch0);
        code.MSR(oaknut::SystemReg::FPSR, XZR);
""")
# 4. Vector instructions of 32-bit games have float settings of their own (tiny numbers count as zero). Eden asks not to
#    switch to them and back (Unsafe_IgnoreStandardFPCRValue, as on PCs), but the ARM backend did not know that:
#    each vector instruction with floats set the processor's settings twice, and it stands still for that.
edit(arm/"emit_context.h", "        return fpcr_controlled ? fpcr : fpcr.ASIMDStandardValue();\n", """        if (conf.HasOptimization(OptimizationFlag::Unsafe_IgnoreStandardFPCRValue)) {
            return fpcr;
        }
        return fpcr_controlled ? fpcr : fpcr.ASIMDStandardValue();
""")

# ---- Errors on background threads close the game, not the app ----
# Mario Kart 8 (crash report of 23 December, build e51bea6): an uncaught Vulkan exception on a thread of the core, and
# no error from MoltenVK. It counts visible pixels (occlusion queries). MoltenVK answers VK_NOT_READY for a counter
# that was never started, also when told to wait; the ranges asked for can contain such counters. That was thrown as
# an error, on the fence thread, where nobody catches it. Such a counter has seen nothing: its result stays 0.
query_cpp = Path("src/video_core/renderer_vulkan/vk_query_cache.cpp")
edit(query_cpp, """        case VK_SUCCESS:
            return;
        case VK_ERROR_DEVICE_LOST:
            device.ReportLoss();
""", """        case VK_SUCCESS:
        case VK_NOT_READY: // (the others in the range have been written)
            return;
        case VK_ERROR_DEVICE_LOST:
            device.ReportLoss();
""")
# Every Vulkan error says its name in the log before it is thrown: the app's crash report can't read it
wrapper_h = Path("src/video_core/vulkan_common/vulkan_wrapper.h")
edit(wrapper_h, "    explicit Exception(VkResult result_) : result{result_} {}\n", """    explicit Exception(VkResult result_) : result{result_} {
        LOG_ERROR(Render_Vulkan, "Vulkan error: {} ({})", what(), static_cast<int>(result_));
    }
""")
edit(stats, "// Before work goes to the GPU: not while the app is in the background\n", """// Runs something of the graphics on a thread that has no other way to report an error. False: the game closes
template <typename F>
bool HKGuard(const char* where, F&& work) {
    try {
        work();
        return true;
    } catch (const std::exception& e) {
        LOG_CRITICAL(Render_Vulkan, "{} failed, the game closes: {}", where, e.what());
    } catch (...) {
        LOG_CRITICAL(Render_Vulkan, "{} failed, the game closes", where);
    }
    hk_failed = true;
    return false;
}
// Before work goes to the GPU: not while the app is in the background
""")
edit(stats, "#include <thread>\n", "#include <exception>\n#include <thread>\n#include \"common/logging.h\"\n")
# The fence thread: whoever waits for a fence has to hear of it all the same, or the game could not even be closed
fence = Path("src/video_core/fence_manager.h")
edit(fence, """            if (!current_fence->IsStubbed()) {
                WaitFence(current_fence);
            }
            PopAsyncFlushes();
            for (auto& operation : current_operations) {
                operation();
            }
            {
                std::unique_lock lock(ring_guard);""", """            if (!Common::hk_failed) {
                Common::HKGuard("Waiting for the GPU", [&] {
                    if (!current_fence->IsStubbed()) {
                        WaitFence(current_fence);
                    }
                    PopAsyncFlushes();
                });
            }
            for (auto& operation : current_operations) {
                Common::HKGuard("What follows a fence", operation);
            }
            {
                std::unique_lock lock(ring_guard);""")
text = fence.read_text(); first = text.index("#include"); fence.write_text(text[:first] + '#include "common/hinoki_stats.h"\n' + text[first:])
worker_h = Path("src/common/thread_worker.h")
edit(worker_h, """                    if constexpr (with_state) {
                        task(&state);
                    } else {
                        task();
                    }
""", """                    HKGuard(thread_name.c_str(), [&] {
                        if constexpr (with_state) {
                            task(&state);
                        } else {
                            task();
                        }
                    });
""")
edit(worker_h, '#include "common/polyfill_thread.h"\n', '#include "common/hinoki_stats.h"\n#include "common/polyfill_thread.h"\n')
# (a shader whose building failed never gets ready: not to be waited for once the game closes)
for name in ["vk_graphics_pipeline.cpp", "vk_compute_pipeline.cpp"]:
    edit(Path("src/video_core/renderer_vulkan") / name, "            build_condvar.wait(lock, [this] { return is_built.load(std::memory_order::relaxed); });\n",
         """            while (!build_condvar.wait_for(lock, std::chrono::milliseconds(100),
                                           [this] { return is_built.load(std::memory_order::relaxed); })) {
                if (Common::hk_failed) throw vk::Exception(VK_ERROR_UNKNOWN);
            }
""")
compute_cpp = Path("src/video_core/renderer_vulkan/vk_compute_pipeline.cpp")
if "common/hinoki_stats.h" not in compute_cpp.read_text():
    text = compute_cpp.read_text(); first = text.index("#include")
    compute_cpp.write_text(text[:first] + '#include <chrono>\n#include "common/hinoki_stats.h"\n' + text[first:])
edit(Path("src/video_core/renderer_vulkan/vk_present_manager.cpp"), "            CopyToSwapchain(frame);\n\n            // Free the frame for reuse",
     '            if (!Common::hk_failed) Common::HKGuard("Showing the picture", [&] { CopyToSwapchain(frame); });\n\n            // Free the frame for reuse')
text = Path("src/video_core/renderer_vulkan/vk_present_manager.cpp").read_text()
if "common/hinoki_stats.h" not in text:
    first = text.index("#include"); Path("src/video_core/renderer_vulkan/vk_present_manager.cpp").write_text(text[:first] + '#include "common/hinoki_stats.h"\n' + text[first:])
# What the game's own threads ask of the graphics (memory they change or free): an error there went through the
# compiled code of the game, which nothing can be thrown through
text = rasterizer_cpp.read_text()
for name in ["FlushRegion", "InvalidateRegion", "InnerInvalidation", "OnCacheInvalidation", "UnmapMemory", "ModifyGPUMemory", "FlushAndInvalidateRegion"]:
    a = text.index(f"\nvoid RasterizerVulkan::{name}(") + 1
    b = text.index("{\n", a); c = text.index("\n}\n", b)
    text = text[:b] + "{\n    if (Common::hk_failed) return;\n    Common::HKGuard(\"" + name + "\", [&] {" + text[b + 1:c] + "\n    });\n}\n" + text[c + 3:]
rasterizer_cpp.write_text(text)

# ---- Sound: its own thread, at the pace of the loudspeaker ----
# Sound left the core with the pictures: 800 frames at once (17 ms), out of queues that hold 4 times 240 (20 ms), and
# not at all while a picture was late. Every small delay was a gap. It is fetched 240 frames at a time now, when the
# loudspeaker needs them and when they are there.
sink_h = Path("src/audio_core/sink/sink_stream.h")
edit(sink_h, """    u32 GetQueueSize() const {
        return queued_buffers.load();
    }
""", """    u32 GetQueueSize() const {
        return queued_buffers.load();
    }

    /// Frames that could be played now
    std::size_t HKReadyFrames() const {
        return samples_buffer.Size() / (device_channels ? device_channels : 2);
    }
    /// For the thread that fetches the sound: since when there has been nothing, and whether it is left out
    std::chrono::steady_clock::time_point hk_empty_since{};
    bool hk_idle{true};
""")
sink_cpp = Path("src/audio_core/sink/sink_stream.cpp")
# (a gap held the last value and then jumped to the next one: two clicks)
edit(sink_cpp, """                for (size_t i = frames_written; i < num_frames; i++)
                    std::memcpy(&output_buffer[i * frame_size], last_frame.data(), frame_size_bytes);
                frames_written = num_frames;
""", """                for (size_t i = frames_written; i < num_frames; i++) {
                    for (size_t channel = 0; channel < frame_size; channel++) {
                        last_frame[channel] = static_cast<s16>(last_frame[channel] * 15 / 16);
                        output_buffer[i * frame_size + channel] = last_frame[channel];
                    }
                }
                frames_written = num_frames;
                hk_fade_in = 0;
""")
edit(sink_cpp, """        samples_buffer.Pop(&output_buffer[frames_written * frame_size], frames_available * frame_size);
""", """        samples_buffer.Pop(&output_buffer[frames_written * frame_size], frames_available * frame_size);
        for (size_t i = 0; i < frames_available && hk_fade_in < 96; i++, hk_fade_in++) {
            for (size_t channel = 0; channel < frame_size; channel++) {
                s16& sample = output_buffer[(frames_written + i) * frame_size + channel];
                sample = static_cast<s16>(sample * static_cast<s32>(hk_fade_in) / 96);
            }
        }
""")
edit(sink_h, "    std::array<s16, MaxChannels> last_frame{};\n", "    std::array<s16, MaxChannels> last_frame{};\n    std::size_t hk_fade_in{96};\n")
audio_cpp = Path("src/libretro_core/retro_audio.cpp")
edit(audio_cpp, """    /// Hand `frames` of silence to every running capture stream.""", """    /// Whether `frames` can be fetched without a gap: every stream that plays has them. `some`: at least one has
    bool Ready(std::size_t frames, bool& some);

    /// Hand `frames` of silence to every running capture stream.""")
edit(audio_cpp, """bool LibretroSink::MixInto(""", """bool LibretroSink::Ready(std::size_t frames, bool& some) {
    bool all = true;
    const auto now = std::chrono::steady_clock::now();
    std::scoped_lock lk{streams_mutex};
    for (StreamEntry& entry : streams) {
        if (entry.type == StreamType::In || entry.stream->IsPaused()) {
            continue;
        }
        SinkStream& stream = *entry.stream;
        const std::size_t ready = stream.HKReadyFrames();
        if (ready >= frames) {
            some = true;
            stream.hk_idle = false;
            stream.hk_empty_since = now;
        } else if (!stream.hk_idle) {
            // (one that got nothing for a while has ended: the others don't wait for it)
            if (now - stream.hk_empty_since > std::chrono::milliseconds(120)) {
                stream.hk_idle = true;
            } else {
                all = false;
            }
        }
    }
    return all && some;
}

bool LibretroSink::MixInto(""")
edit(audio_cpp, """void Pump(retro_audio_sample_batch_t cb) {
""", """static std::jthread hk_sound;

void StartThread(retro_audio_sample_batch_t cb) {
    hk_sound = std::jthread([cb](std::stop_token stop) {
        Common::SetCurrentThreadName("Sound");
        Common::SetCurrentThreadPriority(Common::ThreadPriority::Critical);
        Common::SetCurrentThreadToPerformanceCores();
        constexpr std::size_t piece = 240; // what the game's mixer makes at a time
        using Clock = std::chrono::steady_clock;
        auto alone = Clock::now();
        while (!stop.stop_requested()) {
            unsigned buffered = 0;
            const int wanted = HKSoundWanted(&buffered);
            if (wanted < 0) {
                // No loudspeaker: the sound still has to go somewhere at its usual pace
                PullFrames(piece);
                g_staging.clear();
                alone = std::max(alone + std::chrono::milliseconds(5), Clock::now() - std::chrono::milliseconds(20));
                std::this_thread::sleep_until(alone);
                continue;
            }
            alone = Clock::now();
            bool some = false, all = true;
            if (wanted >= static_cast<int>(piece)) {
                std::scoped_lock lk{g_sink_mutex};
                for (LibretroSink* const sink : g_sinks) {
                    bool here = false;
                    all &= sink->Ready(piece, here) || !here;
                    some |= here;
                }
            }
            // One stream is late: the others wait for it until it gets tight
            if (some && (all || buffered < 2 * piece)) {
                PullFrames(piece);
                cb(g_staging.data(), piece);
                g_staging.clear();
                continue;
            }
            std::this_thread::sleep_for(std::chrono::milliseconds(1));
        }
    });
}

void StopThread() {
    hk_sound = {};
    g_staging.clear();
}

void Pump(retro_audio_sample_batch_t cb) {
""")
edit(audio_cpp, '#include "common/logging.h"\n', '#include "common/logging.h"\n#include "common/polyfill_thread.h"\n#include "common/thread.h"\n')
edit(audio_cpp, "#include <algorithm>\n", "#include <algorithm>\n#include <chrono>\n#include <thread>\n")
edit(audio_cpp, "namespace AudioCore::Sink {\n// Defined in", '/// Frames the loudspeaker has room for (what it has: buffered), -1: there is none\nextern "C" int HKSoundWanted(unsigned* buffered);\n\nnamespace AudioCore::Sink {\n// Defined in')
edit(audio_cpp.with_suffix(".h"), "void Pump(retro_audio_sample_batch_t cb);", "void Pump(retro_audio_sample_batch_t cb);\n\n/// While a game runs a thread of its own does that, at the pace of the loudspeaker\nvoid StartThread(retro_audio_sample_batch_t cb);\nvoid StopThread();")
edit(core, """    using AudioClock = std::chrono::steady_clock;
    constexpr auto tick = std::chrono::nanoseconds{16666667};
    const auto now = AudioClock::now();
    static thread_local auto next_audio = now;
    if (now - next_audio > tick * 4) next_audio = now;
    for (int i = 0; i < 4 && next_audio <= now; ++i) {
        LibretroCore::Audio::Pump(g_audio_batch_cb);
        next_audio += tick;
    }
""", "")
edit(core, """    g_game_loaded.store(true, std::memory_order_release);
    LOG_INFO(Frontend, "libretro: running");
""", """    g_game_loaded.store(true, std::memory_order_release);
    if (g_audio_batch_cb) LibretroCore::Audio::StartThread(g_audio_batch_cb);
    LOG_INFO(Frontend, "libretro: running");
""")
edit(core, """    LibretroCore::GetRetroInput().OnGameUnloaded();
    StopEmulation();
""", """    LibretroCore::GetRetroInput().OnGameUnloaded();
    LibretroCore::Audio::StopThread();
    StopEmulation();
""")
# The phone's side. The first gap makes it keep a little more in reserve, up to 50 ms more.
text = bridge.read_text()
a = text.index("static void CloseOutput(void) {"); b = text.index("static void OpenOutput(void) {", a)
text = text[:b].replace("static void CloseOutput(void) {\n", "static void CloseQueue(void) {\n", 1) + text[b:]
for before, after, count in [
    ("static void OpenOutput(void) {\n    CloseOutput();\n    lastCallbacks = stalledRuns = 0;\n    dry = false;\n", "static void OpenQueue(void) {\n    CloseQueue();\n    lastCallbacks = 0;\n    lastCallbackAt = CACurrentMediaTime();\n    dry = true;\n", 1),
    ("            CloseOutput();\n        }\n    }\n}\n", "            CloseQueue();\n        }\n    }\n}\n", 1),
    ("static uint32_t lastCallbacks, stalledRuns, audioLimit;\n", "static uint32_t lastCallbacks, audioLimit;\nstatic double lastCallbackAt;\nstatic _Atomic uint32_t cushion, soundGaps;\nstatic pthread_mutex_t outputLock = PTHREAD_MUTEX_INITIALIZER; // (not for the queue's callback)\nstatic bool outputWanted;\n", 1),
    ("    const bool resuming = dry && available >= 2 * HKChunk;\n", "    const bool resuming = dry && available + HKChunk / 2 >= atomic_load(&cushion);\n    dryFor = dry && !resuming ? dryFor + 1 : dryFor;\n", 1),
    ("    dry = n < HKChunk;\n", "    if (resuming && dryFor < 40 && atomic_load(&consumed)) { // (longer: the game was silent)\n        atomic_fetch_add(&soundGaps, 1);\n        const uint32_t more = atomic_load(&cushion) + HKChunk;\n        atomic_store(&cushion, more < audioLimit ? more : audioLimit);\n    }\n    if (!dry) dryFor = 0;\n    dry = n < HKChunk;\n", 1),
    ("static bool dry;\n", "static bool dry;\nstatic unsigned dryFor;\n", 1),
    ("        audioLimit = delay == 40 ? 1920 : delay == 100 ? 4800 : 2880;\n", "        const uint32_t start = delay == 40 ? 960 : delay == 100 ? 3360 : 1440;\n        audioLimit = start + 2400;\n        atomic_store(&cushion, start);\n", 1),
    ("""    uint32_t count = atomic_load(&callbacks);
    if (count != lastCallbacks) stalledRuns = 0;
    lastCallbacks = count;
    if (++stalledRuns >= 90 || atomic_load(&audioFault)) OpenOutput();
    if (!data || !frames || !atomic_load(&audioActive)) return frames;
""", """    if (!data || !frames) return frames;
    pthread_mutex_lock(&outputLock);
    if (!atomic_load(&audioActive)) {
        pthread_mutex_unlock(&outputLock);
        return frames;
    }
""", 1),
    ("    if (used >= audioLimit) return frames;\n    uint32_t room = audioLimit - used;\n", "    uint32_t room = used < audioLimit ? audioLimit - used : 0;\n", 1),
    ("    atomic_store(&produced, tail + n);\n    return frames;\n}\n", """    atomic_store(&produced, tail + n);
    pthread_mutex_unlock(&outputLock);
    return frames;
}
static void OpenOutput(void) {
    pthread_mutex_lock(&outputLock);
    outputWanted = true;
    OpenQueue();
    pthread_mutex_unlock(&outputLock);
}
static void CloseOutput(void) {
    pthread_mutex_lock(&outputLock);
    outputWanted = false;
    CloseQueue();
    pthread_mutex_unlock(&outputLock);
}
// Called by the sound thread, every millisecond or so
int HKSoundWanted(unsigned *buffered) {
    extern bool HKInBackground(void);
    int wanted = -1;
    pthread_mutex_lock(&outputLock);
    if (outputWanted) {
        const uint32_t count = atomic_load(&callbacks);
        const double now = CACurrentMediaTime();
        if (count != lastCallbacks) {
            lastCallbacks = count;
            lastCallbackAt = now;
        } else if (!HKInBackground() && (now - lastCallbackAt > 1.5 || atomic_load(&audioFault))) {
            OpenQueue(); // (a call or another app took it, or it did not open)
        }
        if (atomic_load(&audioActive)) {
            const uint32_t used = atomic_load(&produced) - atomic_load(&consumed), aim = atomic_load(&cushion);
            *buffered = used;
            wanted = used < aim ? (int)(aim - used) : 0;
        }
    }
    pthread_mutex_unlock(&outputLock);
    return wanted;
}
unsigned HKSoundGaps(void) { return atomic_exchange(&soundGaps, 0); }
""", 1),
]:
    assert text.count(before) == count, (text.count(before), before)
    text = text.replace(before, after)
text = text.replace("#import <AVFoundation/AVFoundation.h>\n", "#import <AVFoundation/AVFoundation.h>\n#import <QuartzCore/CABase.h>\n", 1)
bridge.write_text(text)

# (a stored shader that can't be made any more is left out: it is made again when the game needs it)
edit(cache_c, "            auto pipeline{CreateComputePipeline(pools, key, env_, state.statistics.get(), false)};\n", """            std::unique_ptr<ComputePipeline> pipeline;
            try {
                pipeline = CreateComputePipeline(pools, key, env_, state.statistics.get(), false);
            } catch (const std::exception& e) {
                LOG_WARNING(Render_Vulkan, "A stored shader was left out: {}", e.what());
            }
""")
edit(cache_c, """            auto pipeline{CreateGraphicsPipeline(pools, key, MakeSpan(env_ptrs),
                                                 state.statistics.get(), false)};
""", """            std::unique_ptr<GraphicsPipeline> pipeline;
            try {
                pipeline = CreateGraphicsPipeline(pools, key, MakeSpan(env_ptrs), state.statistics.get(), false);
            } catch (const std::exception& e) {
                LOG_WARNING(Render_Vulkan, "A stored shader was left out: {}", e.what());
            }
""")
# In the log: gaps in the sound, and how long the game's processor stood still for new code
edit(stats, "hk_cpu_compiled{0}, ", "hk_cpu_compiled{0}, hk_cpu_us{0}, ")
edit(stats, 'extern "C" bool HKInBackground();\n', 'extern "C" bool HKInBackground();\nextern "C" unsigned HKSoundGaps();\n')
edit(tex, """                        "Hinoki cpu: {} pieces of code made, all dropped {} times; per picture {:.0f} slow accesses, of "
                        "them {:.0f} to memory the GPU uses and {:.0f} to the clock",
                        made, Common::hk_cpu_clears.exchange(0),""", """                        "Hinoki cpu: {} pieces of code made in {} ms, all dropped {} times; per picture {:.0f} slow accesses, "
                        "of them {:.0f} to memory the GPU uses and {:.0f} to the clock; sound: {} gaps",
                        made, Common::hk_cpu_us.exchange(0) / 1000, Common::hk_cpu_clears.exchange(0),""")
edit(tex, "slow = Common::hk_cpu_slow.exchange(0); made || slow) {", "slow = Common::hk_cpu_slow.exchange(0); true) {")
edit(tex, "static_cast<double>(Common::hk_cpu_clock.exchange(0)) / frames);", "static_cast<double>(Common::hk_cpu_clock.exchange(0)) / frames, HKSoundGaps());")
space = arm/"address_space.cpp"
edit(space, """    GenerateIR(ir_block, descriptor);
    const EmittedBlockInfo block_info = Emit(std::move(ir_block));
    return block_info.entry_point;
""", """    const auto since = std::chrono::steady_clock::now();
    GenerateIR(ir_block, descriptor);
    const CodePtr entry_point = Emit(std::move(ir_block)).entry_point;
    ::Common::hk_cpu_compiled.fetch_add(1, std::memory_order_relaxed);
    hk_ns += static_cast<u64>((std::chrono::steady_clock::now() - since).count());
    if (hk_ns >= 100'000) {
        ::Common::hk_cpu_us.fetch_add(hk_ns / 1000, std::memory_order_relaxed);
        hk_ns %= 1000;
    }
    return entry_point;
""")
edit(space, "#include <bit>\n", "#include <bit>\n#include <chrono>\n\n#include \"common/hinoki_stats.h\"\n")
edit(arm/"address_space.h", "    std::size_t clear_count = 0;\n", "    std::size_t clear_count = 0;\n    u64 hk_ns = 0; // spent on new code and not in the log's count yet\n")
# 5. New code. Before the first run of any code the recompiler decodes it, and the tables of instructions are written as
#    text ("cccc0001000S..."). Turning that into numbers is meant to happen when the emulator is built, but clang did
#    it while the game ran, for some 600 entries for each instruction: three quarters of the time that new code took, and
#    menus that come up for the first time stood still for it.
front = Path("src/dynarmic/src/dynarmic/frontend")
for name, matcher, bits in [("A32/decoder/arm.h", "ArmMatcher", 32), ("A32/decoder/vfp.h", "VFPMatcher", 32), ("A32/decoder/asimd.h", "ASIMDMatcher", 32),
                            ("A32/decoder/thumb16.h", "Thumb16Matcher", 16), ("A32/decoder/thumb32.h", "Thumb32Matcher", 32), ("A64/decoder/a64.h", "Matcher", 32)]:
    edit(front / name, f"        auto const [mask, expect] = DYNARMIC_DECODER_GET_MATCHER({matcher}, fn, name, Decoder::detail::StringToArray<{bits}>(bitstring)); \\\n",
         f"        constexpr auto matched = DYNARMIC_DECODER_GET_MATCHER({matcher}, fn, name, Decoder::detail::StringToArray<{bits}>(bitstring)); \\\n"
         "        constexpr auto mask = std::get<0>(matched); \\\n        constexpr auto expect = std::get<1>(matched); \\\n")
# (what no entry of these two tables can be)
edit(front / "A32/decoder/vfp.h", "    bool const i_uncond = (instruction & 0xF0000000) == 0xF0000000;\n", "    if ((instruction & 0x0C000E00) != 0x0C000A00) return std::nullopt;\n    bool const i_uncond = (instruction & 0xF0000000) == 0xF0000000;\n")
edit(front / "A32/decoder/asimd.h", "static std::optional<ReturnType> DecodeASIMD(V& visitor, u32 instruction) noexcept {\n", "static std::optional<ReturnType> DecodeASIMD(V& visitor, u32 instruction) noexcept {\n    if ((instruction & 0xF8000000) != 0xF0000000) return std::nullopt;\n")
# (a check of the recompiler itself, after each instruction it makes)
edit(arm/"emit_arm64.cpp", "        reg_alloc.AssertAllUnlocked();\n", "")

# ================ 23 December, second part: Wonder's stutter, screens that are late, the HOME Menu ================
# ---- New shaders, several at a time ----
# MoltenVK turns a shader into Metal's language and has it compiled while it holds the lock of the pipeline cache it is
# for. All builders used the same cache, so they stood in line for that part. (On a Mac with three processors Metal's
# compiler itself does two at a time, whoever asks: 1.1 times as fast there. A phone was not measured.) Now the
# shared cache is only asked whether it knows the shaders already. If not, they are made in a cache of their own, which
# is added to the shared one afterwards.
wrapper = Path("src/video_core/vulkan_common/vulkan_wrapper")
edit(wrapper.with_suffix(".cpp"), "    X(vkGetPipelineCacheData);\n", "    X(vkGetPipelineCacheData);\n    X(vkMergePipelineCaches);\n")
edit(wrapper.with_suffix(".h"), "    PFN_vkGetPipelineCacheData vkGetPipelineCacheData{};\n", "    PFN_vkGetPipelineCacheData vkGetPipelineCacheData{};\n    PFN_vkMergePipelineCaches vkMergePipelineCaches{};\n")
device_h = Path("src/video_core/vulkan_common/vulkan_device.h")
edit(device_h, "    FEATURE(EXT, ImageRobustness, IMAGE_ROBUSTNESS, robust_image_access)                           \\\n",
     "    FEATURE(EXT, ImageRobustness, IMAGE_ROBUSTNESS, robust_image_access)                           \\\n"
     "    FEATURE(EXT, PipelineCreationCacheControl, PIPELINE_CREATION_CACHE_CONTROL, pipeline_creation_cache_control) \\\n")
edit(device_h, "    bool HasBrokenParallelShaderCompiling() const {\n", """    /// A pipeline can be asked for on the condition that nothing has to be compiled for it
    bool HKCanLookUpShaders() const {
        return features.pipeline_creation_cache_control.pipelineCreationCacheControl;
    }

    bool HasBrokenParallelShaderCompiling() const {
""")
Path("src/video_core/renderer_vulkan/hk_shader_lanes.h").write_text("""// SPDX-License-Identifier: GPL-3.0-or-later
// Hinoki: pipelines are made in caches of their own, see adapt.py ("New shaders, several at a time")
#pragma once

#include <mutex>
#include <shared_mutex>
#include <type_traits>
#include <vector>

#include "common/hinoki_stats.h"
#include "video_core/vulkan_common/vulkan_device.h"
#include "video_core/vulkan_common/vulkan_wrapper.h"

namespace Vulkan {

/// The shared cache: any number may look something up, but nobody while something is added
inline std::shared_mutex hk_shared_cache;

/// What was made and is not in the shared cache yet
struct HKNewShaders {
    std::mutex lock;
    std::vector<vk::PipelineCache> caches;
};
inline HKNewShaders hk_new_shaders;

/// Goes away after the threads that make shaders, and before the device
struct HKNewShadersEnd {
    ~HKNewShadersEnd() {
        const std::scoped_lock lock{hk_new_shaders.lock};
        hk_new_shaders.caches.clear();
    }
};

/// wait: also when somebody uses the shared cache right now. Else the next one adds it
inline void HKAddNewShaders(const Device& device, const vk::PipelineCache& shared, bool wait) {
    std::unique_lock lock{hk_shared_cache, std::defer_lock};
    if (wait) {
        lock.lock();
    } else if (!lock.try_lock()) {
        return;
    }
    std::vector<vk::PipelineCache> made;
    {
        const std::scoped_lock list{hk_new_shaders.lock};
        made.swap(hk_new_shaders.caches);
    }
    if (made.empty() || !shared) {
        return;
    }
    std::vector<VkPipelineCache> handles;
    for (const auto& cache : made) {
        handles.push_back(*cache);
    }
    device.GetDispatchLoader().vkMergePipelineCaches(*device.GetLogical(), *shared, static_cast<u32>(handles.size()), handles.data());
}

template <typename Info>
vk::Pipeline HKMakePipeline(const Device& device, const vk::PipelineCache& shared, Info info) {
    const auto& dld = device.GetDispatchLoader();
    const VkDevice logical = *device.GetLogical();
    const auto make = [&](VkPipelineCache cache, VkPipeline& out) {
        if constexpr (std::is_same_v<Info, VkGraphicsPipelineCreateInfo>) {
            return dld.vkCreateGraphicsPipelines(logical, cache, 1, &info, nullptr, &out);
        } else {
            return dld.vkCreateComputePipelines(logical, cache, 1, &info, nullptr, &out);
        }
    };
    VkPipeline pipeline = VK_NULL_HANDLE;
    if (!shared || !device.HKCanLookUpShaders()) {
        vk::Check(make(*shared, pipeline));
        return vk::Pipeline(pipeline, logical, dld);
    }
    {
        const std::shared_lock lock{hk_shared_cache};
        const VkPipelineCreateFlags flags = info.flags;
        info.flags |= VK_PIPELINE_CREATE_FAIL_ON_PIPELINE_COMPILE_REQUIRED_BIT;
        const VkResult known = make(*shared, pipeline);
        info.flags = flags;
        if (known == VK_SUCCESS && pipeline != VK_NULL_HANDLE) {
            ++Common::hk_shaders_known;
            return vk::Pipeline(pipeline, logical, dld);
        }
    }
    auto own = device.GetLogical().CreatePipelineCache({
        .sType = VK_STRUCTURE_TYPE_PIPELINE_CACHE_CREATE_INFO,
        .pNext = nullptr,
        .flags = 0,
        .initialDataSize = 0,
        .pInitialData = nullptr,
    });
    pipeline = VK_NULL_HANDLE;
    vk::Check(make(*own, pipeline));
    ++Common::hk_shaders_made;
    {
        const std::scoped_lock list{hk_new_shaders.lock};
        hk_new_shaders.caches.push_back(std::move(own));
    }
    HKAddNewShaders(device, shared, false);
    return vk::Pipeline(pipeline, logical, dld);
}

} // namespace Vulkan
""")
edit(stats, "hk_cpu_clears{0}, ", "hk_cpu_clears{0}, hk_cpu_changes{0}, hk_code_used{0}, hk_shaders_known{0}, hk_shaders_made{0}, hk_pictures_skipped{0}, ")
compute_c = Path("src/video_core/renderer_vulkan/vk_compute_pipeline.cpp")
edit(pipe, "    pipeline = device.GetLogical().CreateGraphicsPipeline({\n", "    pipeline = HKMakePipeline(device, pipeline_cache, VkGraphicsPipelineCreateInfo{\n")
edit(pipe, "        .basePipelineIndex = 0,\n    }, *pipeline_cache);\n", "        .basePipelineIndex = 0,\n    });\n")
edit(compute_c, "device.GetLogical().CreateComputePipeline(compute_ci, *pipeline_cache);", "HKMakePipeline(device, pipeline_cache, compute_ci);")
for source in (pipe, compute_c, cache_h):
    text = source.read_text()
    at = text.index("\nnamespace ") # (after all other headers)
    source.write_text(text[:at] + '#include "video_core/renderer_vulkan/hk_shader_lanes.h"\n' + text[at:])
edit(cache_h, "    Common::ThreadWorker serialization_thread;\n    Common::ThreadWorker workers;\n", "    HKNewShadersEnd hk_new_shaders_end;\n    Common::ThreadWorker serialization_thread;\n    Common::ThreadWorker workers;\n")
edit(cache_c, "    if (pipeline_cache) {\n        pipeline_cache.Read(&cache_size, nullptr);\n", "    HKAddNewShaders(device, pipeline_cache, true);\n    if (pipeline_cache) {\n        const std::shared_lock reading{hk_shared_cache};\n        pipeline_cache.Read(&cache_size, nullptr);\n")
edit(cache_c, "    if (use_vulkan_pipeline_cache) {\n        vulkan_pipeline_cache_filename = base_dir", "    if (use_vulkan_pipeline_cache) {\n        HKAddNewShaders(device, vulkan_pipeline_cache, true);\n        vulkan_pipeline_cache_filename = base_dir")
edit(cache_c, "    return std::min<size_t>(max_core_threads, 3);", "    return std::min<size_t>(max_core_threads, HKCompact() ? 3 : 4);")
# What a picture waits for is built in the order it is needed in. (The last one came first, so the one the picture
# stood still for came last.)
edit(worker, "    std::deque<Task> requests;", "    std::deque<Task> urgent; // before all requests\n    std::deque<Task> requests;")
edit(worker, "            requests.emplace_front(std::move(work));", "            urgent.emplace_back(std::move(work));")
edit(worker, "                        if (requests.empty()) {\n", "                        if (requests.empty() && urgent.empty()) {\n")
edit(worker, "                                       [this] { return !requests.empty(); });", "                                       [this] { return !requests.empty() || !urgent.empty(); });")
edit(worker, """                        task = std::move(requests.front());
                        requests.pop_front();
""", """                        auto& from = urgent.empty() ? requests : urgent;
                        task = std::move(from.front());
                        from.pop_front();
""")
# Draws that can be left out until their shader is there: also into shadow maps (they have no colours) and small
# pictures, once the game has drawn them anew for half a second. What is drawn only once is still waited for.
edit(cache_c, """    const auto& target{regs.rt[regs.rt_control.Map(0)]};
    const GPUVAddr address = regs.rt_control.count != 0 ? target.Address() : 0;
""", """    const auto& target{regs.rt[regs.rt_control.Map(0)]};
    const GPUVAddr address = regs.rt_control.count != 0 && target.Address() != 0 ? target.Address()
                             : regs.zeta_enable != 0                             ? regs.zeta.Address()
                                                                                 : 0;
""")
edit(cache_c, """    const auto& target{regs.rt[regs.rt_control.Map(0)]};
    if (target.width < 640 || target.height < 360) {
        return false;
    }
""", """    const auto& target{regs.rt[regs.rt_control.Map(0)]};
    const bool colours = regs.rt_control.count != 0 && target.Address() != 0;
    if ((!colours || target.width < 640 || target.height < 360) && hk_streak < 30) {
        return false;
    }
""")

# A level that is new needs a hundred of them at once, and in its first pictures nothing has been drawn anew for long.
# The picture waits for four at most; what else is drawn into the large picture appears when its shader is ready.
edit(stats, "inline std::atomic<std::uint64_t> hk_built_behind{0}, ", "inline std::atomic<int> hk_awaited{0}; // pipelines that a picture waits for\ninline std::atomic<std::uint64_t> hk_built_behind{0}, ")
edit(pipe, "        worker_thread->QueueUrgent(std::move(func));\n", """        ++Common::hk_awaited;
        worker_thread->QueueUrgent([func_ = std::move(func)]() mutable {
            func_();
            --Common::hk_awaited;
        });
""")
edit(core, "    Common::hk_failed = false;\n    Common::hk_closing = false;\n", "    Common::hk_failed = false;\n    Common::hk_closing = false;\n    Common::hk_awaited = 0;\n")
edit(cache_c, "    if (!use_asynchronous_shaders || hk_streak < 8) {\n", "    if (!use_asynchronous_shaders || hk_streak < (Common::hk_awaited >= 4 ? 1u : 8u)) {\n")

# ---- A screen that is late ----
# When all pictures were still on their way to the screen, the graphics thread waited for one to come back. It did that
# on every picture once the queue was full, 14 ms each, and the game ran at 45 instead of 60. That picture is left out
# now and the game goes on.
manager = Path("src/video_core/renderer_vulkan/vk_present_manager")
edit(manager.with_suffix(".h"), "    Frame* GetRenderFrame();\n", "    Frame* GetRenderFrame();\n\n    /// The same, but nullptr if there is none within this time\n    Frame* TryGetRenderFrame(std::chrono::milliseconds patience);\n")
text = manager.with_suffix(".h").read_text()
at = text.index("#include <")
manager.with_suffix(".h").write_text(text[:at] + "#include <chrono>\n" + text[at:])
edit(manager.with_suffix(".cpp"), "void PresentManager::Present(Frame* frame) {\n", """Frame* PresentManager::TryGetRenderFrame(std::chrono::milliseconds patience) {
    const auto until = std::chrono::steady_clock::now() + patience;
    std::unique_lock lock{free_mutex};
    if (!free_cv.wait_until(lock, until, [this] { return !free_queue.empty(); })) {
        return nullptr;
    }
    Frame* const frame = free_queue.front();
    const auto left = std::max<s64>(0, std::chrono::duration_cast<std::chrono::nanoseconds>(
                                           until - std::chrono::steady_clock::now()).count());
    if (frame->present_done.Wait(static_cast<u64>(left)) != VK_SUCCESS) {
        return nullptr;
    }
    free_queue.pop_front();
    frame->present_done.Reset();
    return frame;
}

void PresentManager::Present(Frame* frame) {
""")
edit(vk_renderer, "    Frame* frame = present_manager.GetRenderFrame();\n    Common::HKAddTime(Common::hk_present_wait, frame_start);\n", """    Frame* frame = present_manager.TryGetRenderFrame(std::chrono::milliseconds(4));
    Common::HKAddTime(Common::hk_present_wait, frame_start);
    if (!frame) {
        ++Common::hk_pictures_skipped;
        scheduler.Flush();
        gpu.RendererFrameEndNotify();
        rasterizer.TickFrame();
        return;
    }
""")

# ---- The HOME Menu ----
# It ran with "high accuracy", out of caution: the processor waited for the phone's GPU whenever the menu read memory
# that the GPU had used (1700 times a picture), and each step of a picture waited for the one before: 42 pictures a
# second with an idle processor. Now it runs as games do. Its shaders are kept, too.
edit(core, '    const bool accurate_gpu = system_applet || ReadBoolOption("eden_accurate", false);', '    const bool accurate_gpu = !system_applet && ReadBoolOption("eden_accurate", false);\n'
     '    // (commands that the GPU wrote itself are waited for in system software: it costs nothing where there are none)\n'
     '    Settings::values.dma_accuracy.SetValue(system_applet ? Settings::DmaAccuracy::Safe : Settings::DmaAccuracy::Default);')
edit(core, """    if (params.applet_id == Service::AM::AppletId::Application &&
        Settings::values.use_disk_shader_cache.GetValue()) {
        const auto id = g_system->GetApplicationProcessProgramID();
""", """    if ((home || params.applet_id == Service::AM::AppletId::Application) &&
        Settings::values.use_disk_shader_cache.GetValue()) {
        const auto id = home ? params.program_id : g_system->GetApplicationProcessProgramID();
""")
# A game that is started from the HOME Menu ran inside its session: with the menu's settings, without its own stored
# shaders, mods and options, beside the menu in memory. Now the app closes the menu and starts the game as from the
# library.
edit(core, "static void HKAddContainer(const char* path) {\n", """// Which file each game of the HOME Menu is
static std::map<u64, std::string> hk_home_games;
extern "C" void HKLaunchFile(const char* path);
extern "C" bool HKLaunchFromHome(unsigned long long program) {
    const auto game = hk_home_games.find(program);
    if (!hk_library || game == hk_home_games.end()) return false;
    LOG_WARNING(Frontend, "HOME starts {:016X}: the app takes over", program);
    HKLaunchFile(game->second.c_str());
    return true;
}

static void HKAddContainer(const char* path) {
""")
edit(core, """                auto loader = Loader::GetLoader(*g_system, file);
                std::vector<u8> icon;
""", """                auto loader = Loader::GetLoader(*g_system, file);
                u64 program{};
                if (loader && loader->ReadProgramId(program) == Loader::ResultStatus::Success && program) hk_home_games[program] = path;
                std::vector<u8> icon;
""")
edit(core, "                hk_library->AddEntry(FileSys::TitleType::Application, FileSys::ContentRecordType::Program, id, file);\n",
     "            {\n                hk_library->AddEntry(FileSys::TitleType::Application, FileSys::ContentRecordType::Program, id, file);\n                hk_home_games[id] = path;\n            }\n")
edit(core, "            if (!clean_home) HKVisitLibrary(HKAddContainer);", "            hk_home_games.clear();\n            if (!clean_home) HKVisitLibrary(HKAddContainer);")
text = core.read_text()
at = text.index("\n#include ") + 1
core.write_text(text[:at] + "#include <map>\n" + text[at:])
accessor = Path("src/core/hle/service/am/service/application_accessor.cpp")
edit(accessor, """    LOG_INFO(Service_AM, "called");
    m_applet->process->Run();
""", """    LOG_INFO(Service_AM, "called");
    if (HKLaunchFromHome(m_applet->program_id)) {
        R_SUCCEED(); // (the menu shows its own way into the game until it is closed)
    }
    m_applet->process->Run();
""")
edit(accessor, "\nnamespace Service::AM {\n", '\nextern "C" bool HKLaunchFromHome(unsigned long long program);\n\nnamespace Service::AM {\n')

# ---- The log ----
edit(gpu_thread, "            state.queue.PopWait(next, stop_token);\n", """            {
                const Common::HKWaiting idle{Common::hk_idle_us};
                state.queue.PopWait(next, stop_token);
            }
""")
# (nothing to do: the game's own processor was busy, or the game waited for something, such as its file)
edit(stats, "hk_shader_us{0}, hk_gpu_us{0};\n", "hk_shader_us{0}, hk_gpu_us{0}, hk_idle_us{0};\n")
edit(stats, "    std::uint64_t shader = 0, gpu = 0; // the sums", "    std::uint64_t shader = 0, gpu = 0, idle = 0; // the sums")
edit(stats, "    double ms = 0, shader_ms = 0, gpu_ms = 0;\n", "    double ms = 0, shader_ms = 0, gpu_ms = 0, idle_ms = 0;\n")
edit(stats, "        const std::uint64_t s = hk_shader_us, g = hk_gpu_us;\n", "        const std::uint64_t s = hk_shader_us, g = hk_gpu_us, i = hk_idle_us;\n")
edit(stats, "                gpu_ms = static_cast<double>(g - gpu) / 1000.0;\n", "                gpu_ms = static_cast<double>(g - gpu) / 1000.0;\n                idle_ms = static_cast<double>(i - idle) / 1000.0;\n")
edit(stats, "        gpu = g;\n", "        gpu = g;\n        idle = i;\n")
edit(tex, """of it {:.0f} ms for shaders and {:.0f} ms for the GPU; "
                    "{} pictures took over 50 ms",
                    hk_longest.ms, hk_longest.shader_ms, hk_longest.gpu_ms, hk_longest.over_50);
""", """of it {:.0f} ms for shaders, {:.0f} ms for the GPU and {:.0f} ms for the game; "
                    "{} pictures took over 50 ms; shaders known {}, made {}; {} pictures left out for a late screen",
                    hk_longest.ms, hk_longest.shader_ms, hk_longest.gpu_ms, hk_longest.idle_ms, hk_longest.over_50,
                    Common::hk_shaders_known.exchange(0), Common::hk_shaders_made.exchange(0), Common::hk_pictures_skipped.exchange(0));
""")
edit(tex, "        hk_longest.gpu = Common::hk_gpu_us;\n", "        hk_longest.gpu = Common::hk_gpu_us;\n        hk_longest.idle = Common::hk_idle_us;\n")
edit(tex, """made in {} ms, all dropped {} times; per picture""", """made in {} ms ({} MiB in use), full {} times, changed {} times; per picture""")
edit(tex, "Common::hk_cpu_us.exchange(0) / 1000, Common::hk_cpu_clears.exchange(0),", "Common::hk_cpu_us.exchange(0) / 1000, Common::hk_code_used.load() >> 20, Common::hk_cpu_clears.exchange(0), Common::hk_cpu_changes.exchange(0),")

# ================ 23 December, third part: closing the HOME Menu ================
# The HOME Menu is the only program that asks for the "general channel". Its event lives in the memory of the
# console, and was let go after that memory: closing HOME crashed the app.
edit(engine, "        services.reset();\n        service_manager.reset();\n", """        services.reset();
        service_manager.reset();
        {
            std::scoped_lock lk{general_channel_mutex};
            general_channel_event.reset();
            general_channel_context.reset();
            general_channel.clear();
        }
""")
# The last lines before a crash were still in memory: what closing does is in the file at once
edit(engine, '            LOG_WARNING(Core, "Closing the game: {} done", name);\n', '            LOG_WARNING(Core, "Closing the game: {} done", name);\n            Common::Log::Stop(); // (writes out what is waiting)\n')
for name in ["window", "library", "system"]:
    edit(core, f'    LOG_WARNING(Frontend, "Closing: {name} gone");\n', f'    LOG_WARNING(Frontend, "Closing: {name} gone");\n    Common::Log::Stop();\n')
# The first line about the speed had nothing to compare with
edit(tex, "    hk_longest.Picture();\n", "    hk_longest.Picture();\n    if (frame_tick == 30) HKReport(frame_tick);\n")
