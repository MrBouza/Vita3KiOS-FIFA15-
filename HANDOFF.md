# Hinoki: handoff notes

Everything the previous assistant knew about this project, for whoever picks it up next.
Current as of **4 Dec 2026, evening** (`main` at `6f2dbf01c`, the merge of the Metal 3DS renderer; CI green). Last published release: **v1.7.1** (3 Dec 2026).
The next release is **Hinoki 2.0**, not out yet.

Read sections 0 to 3 before doing anything. Section 4 onward is reference.

---

## 0. Where things stand right now

- The owner (Jayden) tests **test builds of 2.0** on his iPhone 16. Latest build: `6f2dbf01c` (CI
  green). What he has confirmed on the device:
  - **Save states work** (save and load, Gravity Rush), from the load-fix build onward.
  - **Loading a state in Danganronpa: Ultra Despair Girls crashed.** No log yet. First suspect: the
    video decoder (UDG plays videos; `videodec` is rebuilt on load without the frames it was in the
    middle of, and AvPlayer is refused but SceVideodec isn't). Ask for the `vita3k.log` and crash
    report right after the crash, then either fix the restore or refuse saving while a video decodes.
  - Frame generation worked but was uneven in `5a54905`; the fixes since (hysteresis, heat rule,
    continuous mode) are **not confirmed on the device yet**.
- Untested on the device: continuous frame generation, MetalFX sharpening, vertical home pages, the
  pipeline cache crash fix (Resident Evil Revelations 2 on an iPad), the macro slot fix and the squared
  touch sticks (both from players' Discord reports), and the Metal 3DS renderer.
- **Do not release 2.0 until the owner says so in plain words.** He decides when 2.0 ships.
- The `docs-2.0` branch holds the README, FAQ and website changes for 2.0. **Merge it into `main` only
  on release day** (it describes features players can't have yet).
- Priority set by the owner: **PS Vita first for 2.0** (frame generation, MetalFX, save states, the
  upstream sync, more Vita improvements). The 3DS side is lower priority this release.

### What 2.0 contains (on `main`, unreleased)

| Feature | Files | Status |
|---|---|---|
| One-tap firmware (PSVUPDAT/PSP2UPDAT from PlayStation's servers) | `ios/ui/FirmwareDownload.swift`, Info.plist ATS exception for `update.playstation.net` | CI green, owner used it |
| Community compatibility in the app (status, latest report, recommended settings, prefilled report form) | `ios/ui/CommunityCompat.swift`, `ios/ui/GitHubReport.swift`, `.ci/site/build_compat.py`, `site/` | CI green |
| What's New sheet after an update (and in Settings > About) | `ios/ui/WhatsNew.swift` | CI green |
| Frame generation (per game, experimental; adaptive or continuous) | `renderer/src/vulkan/frame_generation.cpp`, `shaders-builtin/vulkan/fg_*.comp`, `screen_renderer.cpp`, HUD, game menu | works on device; steadiness fixes and continuous mode untested |
| MetalFX screen filter (+ RCAS sharpening since `1696ed54a`) | `renderer/src/vulkan/metalfx_filter.cpp` (Vulkan side), `metalfx_metal.{h,mm}` (Metal side) | CI green; sharpening untested |
| Save states (Vita, experimental) | see §2 | **save and load work on device** (Gravity Rush); loading in UDG crashed (no log yet) |
| Upstream picks: blur/bloom at high res (#4425), leak fixes (#4419), ETC1, NAT type, surface cache 64, etc. | various | CI green |
| 3DS core on Azahar 2127.1 | `vita3k/ios/n3ds/azahar` | CI green |
| 3DS native Metal renderer (Neroli, opt-in) | `vita3k/ios/n3ds/azahar/metal/`, `apply.py` §3 | compiles and links; untested on device |
| Vita home pages scroll vertically | `ios/ui/VitaHomeScreen.swift` | CI green, untested |
| Fixes: pipeline cache crash, macro slots, squared touch sticks | `pipeline_cache.cpp`, `TouchExtras.swift`, `TouchControls.swift` | CI green, untested |

Release notes for 2.0 must not name any game. Credit **Vita3K Enhanced (Unofficial) by mohawku-bit** for
the save-state groundwork (already in the README on `docs-2.0`, in code comments and commit messages).

### Later on 4 Dec 2026 (after `1696ed54a`)

- **Save states load now** (`0a0725039`): every count was written as 32 bits but read as 64
  (`Reader::count`); `state::Writer::count()` now pairs with it everywhere. The modules section was
  also saved after GXM but read before it; saved in read order now (kernel, modules, GXM). File
  format bumped to 2: states from earlier test builds can't be read (they never could).
  **Rule: every count goes through `out.count()` / `in.count()`, and sections are written in the
  order `restore()` reads them.** Still untested on a device after this fix.
- **Continuous frame generation** (per game, `v3k.frameGenContinuous.<TID>`,
  `v3k_set_frame_generation_continuous`): an in-between frame for every game frame, ignoring pace
  and heat. The game menu tile cycles Off → On → Continuous. Adaptive mode now only skips a frame
  that came within 0.2× the pace (Gravity Rush hands frames over in close pairs).
- **CI: one job.** The 3DS core is built inside the IPA job (cached `core3ds-v1-<hash>` at
  `artifacts-3ds`, its ccache in `$RUNNER_TEMP/ccache-azahar`). The separate job waited for a second
  Mac on every push. Typical push: ~13 to 20 min; a change to a header everything includes
  (`kernel/state.h`, `emuenv`) recompiles all ~1,060 files (~35 min, 0 % ccache hits). Mac runners are
  scarce when two builds run at once; a job that never got a runner is cancelled after ~15 min: rerun it.
- **Vita home screen pages scroll vertically** (`VitaHomeScreen.swift`: vertical paged ScrollView,
  `VitaVerticalPager` on iOS 16, arrows up/down at the right edge).
- **Pipeline cache crash** (`pipeline_cache.cpp`): the background save read the driver cache while
  pipelines compiled; MoltenVK returned VK_INCOMPLETE and a size whose allocation threw
  `std::bad_alloc` on that thread (abort). Now a manual size/data read (cap 512 MiB, 3 tries) and a
  try/catch around the whole background save.
- **Macros have their own slot** (`TouchMacro.slot`, 1…10, assigned by `withSlots`/`nextSlot`).
  Layout groups `macro1…10` map to slots, not list positions; default spots come from the slot (5 to a
  column) instead of the count. `TouchLayout.migrateMacroSlotsOnce` converts each saved landscape
  layout once (flag `<layout key>.macroSlots`).
- **Touch sticks are squared** (`TouchControls.swift`, `squared()`): the circle is stretched onto a
  square like real sticks report, so full up plus a little sideways stays full up.
- **Native Metal renderer for the 3DS core, from Neroli** (JMillz269, GPLv3+, commit `b701d94`):
  files vendored as-is in `vita3k/ios/n3ds/azahar/metal/` (see its README), `apply.py` section 3 makes
  the Azahar edits (GraphicsAPI::Metal = 3, `is_metal`, CMake), the core builds with
  `-DENABLE_METAL=ON`. Opt-in: Settings › 3DS › Renderer (and per game), setting `graphics_api`
  (2 Vulkan, 3 Metal), reset to Vulkan before each boot then the saved/game value applied. Credits in
  the app (Neroli; Vita3K Enhanced). The format check skips that folder. It compiles and links; **not
  run on a device yet**. Neroli's extras (frame generation hooks, MetalFX options, screen styles in
  `renderer_metal.h`) are not wired to Hinoki's UI yet. Licence note: with this code the 3DS core is
  GPLv3+, so the IPA as a whole is distributed under GPLv3 (fine: Vita3K and Azahar are "v2 or later").

---

## 1. Owner and rules (fixed, do not break)

- **Who:** Jayden (GitHub `oledz-i`). Direct, gets frustrated by repeated failures on the same game
  (Madden NFL 13 especially). Short reports: what was wrong, what changed, what's still unknown,
  what log to send. Be honest about **CI-verified vs untested on a device**; never claim something
  works on the phone without a log that shows it.
- **When he mentions a "cool idea"**, treat it as a quick question: a short answer, not a project,
  unless he says to build it.
- **When he asks for a plan only** ("don't commit any code"), don't commit; report the plan.
- **He wants real fixes**, not diagnostics-only changes, and wants big work checked and polished
  before it's reported done.
- **Never send his email address anywhere.** Don't ask him to paste secrets (tokens etc.) in chat.
- Bundle ID stays `org.vita3k.ios`. Plain unsigned IPA from GitHub Actions. No TrollStore build.
- **Never release without his explicit OK.** Pushing to `main` builds a test IPA; that's fine.
- **"No new runs"** means the commit message carries `[skip ci]`.
- Release notes never name games. Public docs (website, README) never tell players to grab test
  builds: players get releases only.
- **Landscape Vita touch layout stays untouched.** Portrait has its own layout. Xbox controller theme
  uses letters. Leave PS Vita LiveAreas alone (the art picker is 3DS-only).
- Don't break games that work (Uncharted is the usual canary).
- **Credits** (README and in-app): Vita3K, Azahar (3DS), Tsubomi by 125hz, MrBouza (PRs #1 to #6, the
  16 MB JIT fix), MeloNX by Stossy11 (RAM helper idea, JIT links), Vita3K-Plus by nckstwrt,
  Vita3K Enhanced (Unofficial) by mohawku-bit (save states, on `docs-2.0` until release), xdelta3,
  XZ, 7-Zip/LZMA SDK, zstd, dynarmic/oaknut, MoltenVK, SDL. StikDebug and LiveContainer are not credited.
- **Commits/PRs:** no bare `@name`; end commit messages with the attribution lines your own session
  gives you.
- Decided against: Nintendo DS, Switch. Hinoki is PS Vita + 3DS.

### Releasing (only after his OK)

```
gh workflow run ios.yml -R oledz-i/Hinoki -f release=2.0 -f notes="..."
```

The run builds `Hinoki-<version>.ipa`, makes the GitHub release, and updates
`dist/altstore/source.json`. Never cancel a release run part-way (an earlier cancel deleted the IPA).
If you can't edit a release through the API (403), give him the text instead of re-running.

---

## 2. The 2.0 work in detail

### 2.1 Save states (PS Vita)

**Design: cold restore.** Loading never touches a running game. The game is launched again, its
modules load, and instead of `run_app` the state is put back and its threads are let go. Saving stops
every guest thread at a point where it can be resumed: either before its next guest instruction, or
blocked in a kernel call, which is **made again** on restore (the RPCS3 approach). Condvar waits get a
special resume (`Condvar::resume_wait`). Host C++ objects that games keep in guest memory (GXM contexts,
render targets, sync objects, shader patchers/programs, fibers, NGS systems/racks/voices) are rebuilt
with placement-new over their stale guest bytes.

Groundwork: Vita3K Enhanced (Unofficial) by mohawku-bit (GPL-2.0, an older kernel, warm restore, often
failed its GXM identity check). Taken from it: the inventory of host objects in guest memory, stopping
at a frame boundary, the NGS payload for player/ATRAC9/envelope. The format is PPSSPP-style sections.

**File:** `Documents/savestates/<TITLEID>/slotN.hnkstate` (1 to 6), `undo.hnkstate` (slot 0, "Undo
load", written before every in-game load), thumbnail at `<file>.png`. Format: `HNKSTATE` v1 header
(title id, title, app version, self path, build, time) then zstd chunks `META`, `MEMORY` (8 MiB
pieces), `END`. A load checks title id, app version and self path.

**Save flow** (`vita3k/savestate/src/savestate.cpp`, `save()`): dump the screen for the thumbnail;
un-pause the game (the game menu paused it); then up to **4 tries** of:
1. arm the frame boundary: the thread calling `sceGxmEndScene` parks (1.5 s max);
2. wait for the display queue to drain (1 s). **Vblanks keep running here.**
3. hold every thread (`set_snapshot_hold(true,false)`), wait for all to reach a safe point (3 s);
4. `renderer::finish`;
5. set `kernel.snapshot_active` (this stops the vblank thread) and freeze; check `gxm_ready` and
   `modules_ready`. A transient refusal (frame being shown, scene drawing, audio updating, shader
   compiling, thread busy) lets the game run 50 to 200 ms and tries again; a real one (video, dialog,
   network) fails at once with the reason.

Then: record wake counts, release read protections (GPU-only surfaces written back), write meta
(main thread id, memory layout, kernel `KERN`, GXM, modules `MODS` incl. NGS) and memory to `.tmp`,
check that no thread woke meanwhile, rename, write the PNG. The `Release` RAII object puts the pause
state back however `save()` ends.

**The bug fixed in `1696ed54a`:** `snapshot_active` used to be set at the very start of `save()`. It
stops the vblank thread (`display/src/display.cpp`), so any game whose display callback waits for a
vblank never finished showing its frame, and every save failed with "a frame is still being shown"
(Gravity Rush, Danganronpa: Ultra Despair Girls). Also, "the game is in an ad hoc session" was raised
for every game that calls `sceNetCtlInit` (it starts an idle ad hoc thread); now only
`adhocCondVarReady` or a non-disconnected `adhocState` counts, and after a load
`modules_snapshot::parts::netctl_restart` starts that thread again.

**Restore flow** (`savestate::restore`): during `load_and_run` (session controller) when
`AppLaunchRequest::restore_state_path` is set, after the render thread starts: apply the memory layout,
stream memory back, `kernel.load_snapshot`, `modules_load`, `gxm_load`, `start_sync_thread`, release.

**Where the parts are:**
- `vita3k/util/include/util/state_stream.h`: `state::Writer`/`Reader`, sections (tag, version, length).
- `vita3k/kernel/`: `thread_state.h`/`thread.cpp` (holds, `SnapshotPoint`, wake counts, restore
  constructor, `wait()` honours hold/freeze), `src/snapshot.cpp` (KERN section), sync primitives'
  `save_snapshot`/`load_snapshot`, `Callback` notifications, `KernelObjects::all()`.
- `vita3k/mem/src/snapshot.cpp` (`mem_snapshot`): layout, page-table-aware reads/writes, protections.
- `vita3k/modules/SceGxm/SceGxm.cpp` (bottom): `modules_snapshot::gxm_*`; registries in `gxm/state.h`.
- `vita3k/modules/snapshot.cpp`: `modules_ready/save/load` (sysmem, fiber, audiodec, videodec,
  sharedfb, mjpeg, io, audio ports, display, input, net, NGS). Each module's own part sits in its file.
- `vita3k/ngs/src/snapshot.cpp`: NGS (systems, racks, voices; decoders rebuilt from logical state;
  refuses if `sizeof` of System/Rack/Voice/Patch differs from the saving build).
- `vita3k/io/src/io.cpp`: `io_snapshot_save/load` (files reopened without TRUNC/CREAT, then seek).
- iOS: `ios/ui/SaveStates.swift` (sheet in Vita style, rows, Library section), quick-menu tiles in
  `TouchControls.swift`, bridge `v3k_savestate_*` in `ios/bridge/vita3k_bridge.cpp`, pending
  restore/relaunch in `ios_platform.mm`, `main_ios.cpp` passes the path.

**Still refused (by design, for now):** a playing video (AvPlayer), open sockets/epolls, an ad hoc
session, an open common dialog or IME, deferred GXM contexts with recorded command lists, a message
pipe mid-transfer.

**Known gaps:** with surface sync off, GPU-only surfaces aren't in memory (a render-to-texture may be
stale for a frame after a load); directory read positions reset; audio ports reopen (a short gap).
States from another build may fail (struct sizes, section versions). **Everything here is untested on
a device beyond "saving refused" in `5a54905`.**

Log lines to look for: `Save state: try N: ...` (a transient refusal and retry), `Save state: can't
save now: ...`, `Save state: saved ... in N ms`, and the restore error shown in the session message.

### 2.2 Frame generation

`FrameGenerator` (`renderer/src/vulkan/frame_generation.cpp`): for a ~30 FPS game, an in-between frame
is made from the two latest frames (block-matching motion on a quarter-size luma copy, coarse then
fine, smoothed; pixels moved halfway; untrusted areas fall back to the newer frame) and shown halfway
between them; the real frame waits half a frame (`present_not_before`). Only with V-Sync, not in TV
low-latency mode, not under overlays. Per game: Swift `FrameGeneration` in `GameSettingsView.swift` (UserDefaults `v3k.frameGen.<TID>`), applied with `v3k_set_frame_generation`; toggle in the game menu.

`1696ed54a` (untested) made it steady:
- **Hysteresis** in `new_frame()`: on after 4 game frames at a 22 to 66 ms pace, off only after 20
  outside it; once on, every frame gets an in-between frame unless it came less than 0.4× the pace
  after the previous one. The pace average clamps outliers so one hitch barely moves it.
- **Heat:** it used to stop whenever `thermal::should_step_down()` (phone merely "fair"), which flipped
  it on and off. Now `phone_runs_hot()` in `renderer.cpp`: "serious" (with Keep cool) or Low Power
  Mode, and it stays "hot" until 30 s after that ends.
- HUD (`ios/ui/PerformanceHUD.swift`) always shows a frame-generation line while it's enabled ("+N
  generated" or "Frame generation: waiting"), so the box doesn't jump.
- Hint toast after a minute at a steady 30 FPS (`TouchControls.swift`, `checkFrameGenerationHint`).

If it still flickers: check the log for "The phone is warming up" lines and the HUD line. Next levers:
a minimum on-time, or generating at a fixed 2× cadence locked to vblanks.

### 2.3 MetalFX

Two queues, ordered by a timeline semaphore exported as an `MTLSharedEvent`:
Vulkan copies the frame into `input` and signals N → Metal (`metalfx_metal.mm`, own `MTLCommandQueue`)
waits N, runs `MTLFXSpatialScaler` `input`→`output`, signals N+1 → Vulkan's present submit waits N+1
(compute, transfer and fragment stages), **sharpens `output` with FSR's RCAS** (`fsr_filter_rcas.comp`,
sharpness 0.3 stops; new in `1696ed54a`) into `sharpened`, and blits it to the swapchain.
Metal code must stay in its own `.mm` (Apple's MacTypes `Ptr` clashes with the emulator's) and
`metalfx_metal.h` must be included **after** the vkutil/Vulkan headers (beta extensions).
Heat: MetalFX now steps down to Bilinear only when the phone is hot; heavier filters (FSR, Bicubic,
FXAA, SMAA) still step down when warm, and every filter comes back only after 45 s of cool
(`ScreenRenderer::follow_thermal_filter(warm, hot)`). Log: `MetalFX: WxH -> WxH`.

---

## 3. Build, CI, release, local checks

- **Workflows** (`.github/workflows/`): `ios.yml` (IPA), `ui-preview.yml` (builds the Swift UI and
  takes screenshots: it catches Swift errors fastest), `format.yml` (clang-format 22), `site.yml`
  (website on GitHub Pages), `worker.yml` (reports service), CodeQL, c-cpp, labeler, qt-ts.
- `ios.yml` runs on pushes to `main` except `**.md`, `dist/altstore/**`, `dist/readme/**`,
  `dist/game-fixes.txt`, `dist/mods.json`, `site/**`, `.ci/site/**`, issue templates.
- Watch a commit: `gh run list -R oledz-i/Hinoki -c $(git rev-parse HEAD)`.
  Errors: `gh run view <id> -R oledz-i/Hinoki --log-failed | grep -E "error:"`.
  A macOS runner that never starts: `gh run rerun <id> -R oledz-i/Hinoki`.
- **Swift 6 strict concurrency** is on: anything touching `@MainActor` state from a nonisolated context
  fails `ui-preview` and `iOS` (that broke the first save-state build).
- **No Mac.** Compile-check C++ locally with clang 18 `-fsyntax-only` and the repo's include paths
  (`-std=c++23 -D__cpp_concepts=202002L -DVITA3K_PLATFORM_IOS=1`, plus external includes: fmt,
  spdlog, VulkanMemoryAllocator-Hpp and its Vulkan-Headers, boost, tracy, xxHash, stb, concurrentqueue,
  ddspp, dynarmic). Initialise the submodules VulkanMemoryAllocator-Hpp, concurrentqueue, tracy, ddspp
  and xxHash first. Known Linux-only noise: `io/types.h` `st_atime` errors, and Apple QoS types in
  `util/thermal.h`. For `__APPLE__` files, empty stub headers for `AvailabilityMacros.h`,
  `TargetConditionals.h` and `mach/mach.h` are enough.
- Format with clang-format 18 locally; CI uses 22 (write `T x{}`, not `T x {}`).
- **Translations:** 7 languages in `vita3k/ios/localization/*.lproj/Localizable.strings` (de, es, fr,
  it, ja, pt-BR, zh-Hans; en is the key). Every new user-facing string gets all 7. Swift uses `L("...")`
  or `LocalizedStringKey`. Guide for human translators: `TRANSLATING.md`.
- Deployment target iOS 16.0 (16 is experimental). MoltenVK 1.4.1 static.

---

## 4. Next steps (suggested order)

1. **UDG save state crash:** get the log and crash report, fix it (see §0). Then save and load in two or
   three more games (Madden NFL 13, Uncharted as the canary), load the same slot repeatedly, and load
   after quitting and restarting the game.
2. Ask for a device log with frame generation (adaptive and continuous) and MetalFX on: is it steady
   now? Then a 3DS game on the Metal renderer (Settings › 3DS › Renderer): does it run, and how
   compared with Vulkan? Wire Neroli's extras (its frame generation hooks, MetalFX, screen styles in
   `renderer_metal.h`) only if the owner asks.
3. Save state refusals that matter in his games (deferred contexts, videos), from his logs.
4. More Vita improvements for 2.0 (his call): upstream picks (`git fetch upstream`; check what's
   already in the tree first, many were), performance.
5. 3DS items for 2.0 if he asks (lower priority).
6. Release day only, with his OK: merge `docs-2.0`, write notes without game names, credit Vita3K
   Enhanced (Unofficial) and Neroli, run the release workflow.

---

# Background (older notes, still accurate unless a section above says otherwise)

Older notes call the project "Vita3KiOS"/"Vita3K-iOS" and the IPA `Vita3KiOS-X.Y.Z.ipa`: it is now
Hinoki (`oledz-i/Hinoki`, `Hinoki-X.Y.Z.ipa`). The owner also runs Hinoki inside LiveContainer
(sometimes Strata) with StikDebug for JIT; the iPhone 16 is `iPhone17,3`, A18 GPU, iOS 26.5.2.

## 3. Where things are

### iOS app (`vita3k/ios/`)
- **`main_ios.cpp`:**
  - App entry and the per-game session loop.
  - Watchdog thread: memory/frame log every 10 s, notes "phone hot", force-exits 20 s after Quit
    without writing a crash report.
  - Device-lost handling.
  - Portrait unlock.
  - Pause API: `v3k_set_game_paused`, `v3k_game_paused_by_user`.
  - MoltenVK env vars.
  - Sets `thermal::keep_cool`.
- **`ios_platform.{h,mm}`:**
  - Background tracking.
  - Thermal state observer, which sets `thermal::phone_is_hot`.
  - `keep_cool_enabled`, `portrait_mode_enabled`, `interface_rotation`.
  - Save to Photos.
  - SDL scene-delegate swizzles (launch links `vita3k://`, quick actions, "Open in Vita3K" imports).
- `ios_session.cpp`: logging init, etc.
- `crash_report.cpp`: signal/terminate handlers. Writes `crash-report.txt`; the previous one is kept
  as `last-crash-report.txt`.
- **`jit/ios_jit.cpp`:**
  - JIT region pool: `IOS_JIT_POOL_TARGET = 64` regions × 16 MiB, prepared in one StikDebug request
    at launch.
  - When the pool runs out, `create_thread` fails and the game gets `SCE_KERNEL_ERROR_NO_MEMORY`.
    The app does not crash.
- `patches/0001-oaknut-ios-rwx-jit.patch`: oaknut patch for the JIT region pool. Editing it means
  fixing hunk line counts.
- `game_extras.{h,cpp}`: screenshot, rear touchpad, motion rotation, `v3k_set_portrait_top`.
- `cheats.cpp`: cheats.
- **`bridge/vita3k_bridge.{cpp,h}`:**
  - C API used by Swift: settings JSON and setters, per-game settings, game fixes, compat DB, the
    problem-report zip, session messages, launch/import requests.
  - Per-game setters live in `v3k_set_game_setting`; global ones in `v3k_set_setting_bool/string`.
- `controls/virtual_pad.{h,cpp}`: virtual gamepad, the quit request (steady clock, *not*
  SDL_GetTicks) and pause declarations.
- **`ui/*.swift`** (SwiftUI and UIKit):
  - `LibraryView`, `LibraryModel`, `LibraryHost`: library, launch, imports, quick actions,
    migrations.
  - `SettingsView`, `GameSettingsView`: settings screens.
  - `TouchControls.swift`: on-screen controls, game menu, pause button and Paused banner, layout
    editor, `PortraitMode`, `ControlsViewController`.
  - `PerformanceHUD.swift`: FPS / RAM / thermal overlay.
  - `MenuMusic`, `AnimatedBackground`.
  - The Swift↔C bridging header is `ui/Vita3K-Bridging-Header.h`.
- `Info.plist.in`:
  - Photo and motion usage strings.
  - URL scheme `vita3k`.
  - Document types: vpk, pkg, pup, zip (as Alternate).
- **`ios_target.cmake`:** sources, frameworks and the deployment target. New iOS files must be added
  here.

### Emulator core changes that matter on iOS
- **`app/src/app_init.cpp`:**
  - Game fixes: `DEFAULT_GAME_FIXES`, `find_game_fix`, `apply_fix_setting`,
    `apply_builtin_game_fixes`.
  - `apply_required_game_settings`, which applies even with custom settings: Madden async shaders
    on, Madden CPU optimisations on, FSR → Bilinear.
  - Shutdown sequence with timing logs.
  - The "Game settings:" log line.
- **`renderer/src/vulkan/`:**
  - `renderer.cpp`:
    - MoltenVK layer settings: full image view swizzle, resume lost device, async queue submits,
      concurrent compilation, fast math (precise via `V3K_PRECISE_SHADER_MATH=1`).
    - **Semaphore style 0** (single queue) and **shader compression LZFSE**.
    - Memory mapping methods and `map_memory`.
  - `screen_renderer.cpp`: swapchain, 1 s acquire and fence timeouts on Apple, semaphores renewed on
    rebuild.
  - `context.cpp`: the frame fence waits are abortable.
  - `pipeline_cache.cpp`:
    - Async compile workers (≥4 on iOS).
    - `failed_pipeline()` marker when Metal refuses a pipeline; its draws are skipped.
    - Damaged cache files are deleted.
    - The cache is not saved after device lost.
    - Atomic tmp+rename save.
    - Metal vertex layout helpers.
  - `scene.cpp`: triangle fans → lists, odd-stride restride/repack, vertex layout diagnostics.
  - `device_lost.h` (`renderer/include/renderer/vulkan/`):
    - `tolerate_device_lost` catches `vk::DeviceLostError` on Apple.
    - `count_device_lost`; after 20 errors the game is closed through a callback.
    - Include it via `vkutil.h`, never `vulkan.hpp` directly.
- **`renderer/src/batch.cpp`:**
  - The render loop.
  - The precompile progress bar is throttled to 30 fps.
  - **While paused, no GPU work at all.** iOS kills apps that use the GPU in the background.
- `renderer/include/renderer/display_layout.h`: `tall_window_top`, `tall_window_y`, `can_stretch`
  for portrait.
- **`mem/src/mem.cpp`:**
  - Write-protection tracking. Host pages are **16 KiB on Apple silicon**.
  - `align_to_page`; `release_host_page`, which notifies the segments sharing a page that has to be
    unprotected.
  - External mappings for page-table mode.
- **`kernel/src/kernel.cpp`:**
  - Guest threads use `thermal::game_thread_qos()`.
  - `process_exit` waits 5 s then leaves stuck threads (iOS).
  - Upstream fix: threads created during exit also end.
- `util/include/util/thermal.h`: `keep_cool`, `phone_is_hot`, `game_thread_qos`, `follow_render_qos`.
- `dist/game-fixes.txt`: the downloadable fixes list (format explained in its header). It is cached at
  `cache_path/game-fixes.txt`; `DEFAULT_GAME_FIXES` is the offline fallback.

---

## 4. How features work

### Game fixes
- **Built-ins:** `apply_builtin_game_fixes` applies them only when the game has **no** custom config.
  The downloaded list then overrides them. Games with custom settings get a "Use recommended
  settings" button (`v3k_apply_game_fix`). The label says "applied" when the settings already match
  (`matches` in `v3k_game_fix_json`).
- **Keys:**
  - On/off keys: memory-mapping, native-buffer, surface-sync, high-accuracy, async-shaders,
    texture-cache, shader-cache, fps-hack, cpu-opt, v-sync, stretch, fast-cpu.
  - Valued keys: resolution=X, screen-filter=Name.
  - `fast-cpu` is read on the Swift side per game (`v3k_game_fix_flag`).
- **Current fixes:**
  - Gravity Rush PCSA00011/PCSF00024: surface sync on (fixes the over-bright bloom; Vita3K
    compatibility issue #177).
  - Persona 4 Golden PCSE00120/PCSB00245: memory mapping off. It fixed vertex spikes; the owner found
    this.
  - Madden NFL 13 PCSE00084: mapping on (double buffer), surface sync off, async shaders on, Fast CPU
    off.
  - Disgaea 3: JIT pool raised from 32 to 48.

### Memory mapping and Native buffer
- Methods: `disabled`, `double-buffer` (default), `page-table`. `external-host` is refused on iOS
  because the host pointer alignment is 16K > 4K. Android's `native-buffer` doesn't exist on iOS.
- **"Native buffer"** in the UI = Vita3K's **page-table** mapping (`memory_mapping: page-table`):
  - CPU and GPU share pages. The CPU goes through a page table (a bit slower; no fastmem).
  - With CPU optimisations off, dynarmic gets no page table at all and every access is a callback
    (very slow).
  - The mapped buffer is a dedicated VMA allocation, placed at the same offset within a 16K host page
    as the guest address (fix in 6365ba1f).
- Surface sync needs memory mapping on Vulkan.
- When the GPU fails 20 times (device lost) the game is closed. On the next run the app turns
  background shaders on, or turns mapping off unless the game's fix needs it.

### Portrait mode (`v3k.portraitMode`, default on)
- Games boot in landscape. `main_ios` `on_frame` unlocks portrait 2 s after the first game frame
  (`SDL_HINT_ORIENTATIONS` + `v3k_set_portrait_unlocked`), and turns to portrait at once if the phone
  is upright.
- Why: booting upright stalled the GPU for ~5 s, then device lost (Madden, P4G). Rotating during play
  works. Root cause not found.
- The game picture sits at the top (`v3k_set_portrait_top` from `layoutPortrait`). The controls get
  the bottom, with a separate placements key `v3k.touchLayout.portrait`.

### Last build (ab84ea4f)
- **Memory mapping is one picker:** Double buffer / Native buffer (page-table) / Off.
  - Global setting key: `memory-mapping-mode` via `v3k_set_setting_string`.
  - Per-game: same key via `v3k_set_game_setting`.
  - JSON field: `mappingMode`.
  - Swift enum `MemoryMappingMode` in `GameSettingsView.swift`.
- **Background cache saves:** periodic pipeline cache saves run on a background thread
  (`save_pipeline_cache(true)`, `cache_save_thread`). Exit, background and cleanup saves still run
  synchronously after joining.
- **Texture cache:** `TextureCacheSize` is 2048 on iOS (1024 upstream).

### Pause (46fafde3)
- The top-bar pause button, and Pause/Resume in the game menu, use `v3k_set_game_paused(1, …)`.
- The game menu and the Quit prompt pause the game while open (`reason 2`). Each action calls
  `menuClosed()`. Quit unpauses, then requests exit.
- Pausing stops guest threads and audio, drops input, and `renderer.paused` makes the render loop
  sleep.

### Thermal ("Keep the phone cool", `v3k.keepCool`, default on)
- Guest threads run at QoS USER_INITIATED instead of USER_INTERACTIVE.
- When iOS thermal state is serious or critical, the render loop, GPU-wait thread, vblank and display
  thread step down to USER_INITIATED.

### Other UI features already shipped
- **Library:** compatibility badges (Vita3K compat DB, downloaded daily), quick actions, Add to Home
  Screen links (`vita3k://`), Open in Vita3K for vpk/pkg/zip.
- **Settings:** Report a problem (zip of logs, crash reports, device info and custom configs),
  system language and confirm button, shader/texture options, surface sync (off by default; a
  migration flag turns it back off).
- **Game menu:** screenshots to Photos, rear touchpad toggle, layout editor (drag/pinch),
  show/hide controls.
- **Per game:** precise shader math.
- Performance HUD.
- **FSR is not offered:** the swapchain isn't an RGBA8 storage image. Stale FSR settings are shown
  and run as Bilinear.

---

## 5. Lessons learned (do not repeat)

- **Copying every vertex stream on the CPU** (full Metal repack, b525ade) broke Persona 4 Golden's
  3D: it reads GPU-written data through mapping. It was reverted. Only odd-stride streams are
  realigned now (`metal_stream_layout`: repack only if stride%4≠0 and some offset%4≠0).
- **Surface sync on by default** crashed Madden at boot (memory access storm) and blacked out the
  field. It was reverted to off.
- **Precise shader math** did not fix Gravity Rush; surface sync did.
- Metal has no triangle fans: they are expanded to lists. Vertex strides must be multiples of 4.
- **Unbounded GPU waits** (acquire, fences) froze games and blocked Quit. They are now 1 s steps on
  Apple.
- **SDL_GetTicks restarts when SDL re-initialises.** The Quit watchdog used it and killed the app
  after every clean exit. It now uses the steady clock.
- **The pipeline cache saved after a device lost** was rejected on every later boot
  (`createPipelineCache: ErrorInitializationFailed`), and the game crashed at boot.
  - Now caught: a damaged file is deleted.
  - The cache is not saved after GPU errors.
  - Writes are atomic.
- **vulkan-hpp throws** from `createGraphicsPipeline` when Metal refuses a shader (One Piece Burning
  Blood). Uncaught on a compile thread it aborted the app. It is now caught and the draws are
  skipped.
- **The precompile progress bar drew a frame per shader** (hundreds of presents per second at boot).
  It is throttled to 30 fps.
- **The renderer kept drawing while paused** and in the background. iOS kills background GPU users
  ("crashes when you leave for a bit"). It is now fully idle when paused.
- **16 KiB host pages** break any code assuming 4 KiB `mprotect` granularity. Protections must be
  host-page aligned, and page-table buffers must be host-page congruent. Look for
  "Unhandled/Write to a protected host page" in logs.
- **`include <vulkan.hpp>` directly** (without vkutil's defines) broke designated initializers.
- **iOS-only APIs** in shared code were declared Android-only (`set_rear_touchscreen`,
  `set_display_rotation`). Extend those `#if`s to `VITA3K_PLATFORM_IOS`.

---

## 6. Open issues (most important first)

1. **Madden NFL 13 (PCSE00084):**
   - Vita3K's compatibility list rates it **"In game −", graphics bug** (compatibility issue #1328),
     including on PC.
   - Seen on iOS:
     - Faces and bodies break up without memory mapping.
     - Stray giant triangles in menus and black/missing stadium stands. The last log used Native
       buffer and had 101 unhandled protect faults; fixed in 6365ba1f but **untested on a device**.
     - Earlier, 5 s GPU hangs at boot. Two causes: shaders compiled before drawing (now forced
       async), and booting upright (now boots landscape).
     - The owner's per-game config had CPU optimisations off, giving ~21 FPS. Now forced on.
   - **Next step:** get logs with Native buffer on and off from this build and compare.
2. **Booting a game upright stalls the GPU.** It is worked around by landscape boot; the root cause is
   unknown. It is not semaphores (single-queue style didn't fix it) and not the swapchain rebuild.
   Candidates: something in the first frames with a portrait swapchain, or the precompile overlay in
   portrait.
3. **Persona 4 Golden:**
   - The street/ground renders white in a rainy "Early Morning" scene. Suggested test: per-game
     Precise shader math. Unconfirmed.
   - The hang on the way to school was really the rotation freeze (fixed).
4. **One Piece Burning Blood (PCSE00808):** Metal rejects a shader. It no longer crashes (draws
   skipped), but the cause needs a `vita3k.log`, which names the shader hashes.
5. **Street Fighter X Tekken:** a user on iOS 27 / iPhone 12 crashed earlier (device lost path).
   It is mitigated, unverified.
6. **RAM:** ~2.2–2.6 GB in play. The JIT pool reserves 768 MiB of address space. A possible future
   option is `madvise` on returned JIT regions, but it is risky with StikDebug-prepared memory.
7. **Thermals:** "Serious" in Persona and Madden even after Keep cool. Further levers: frame pacing,
   fewer guest threads at high QoS, lower internal resolution when hot.
8. Madden: per the owner, Native buffer did not fix the deformed face skin (features in place, skin
   misplaced), and the stadium jumbotron is black.
   - Log ff430259 (Native buffer, build 6365ba1): the unhandled protect faults are gone.
   - 4592fec7 decodes texture offsets inside tiled/swizzled render targets correctly. They used the
     linear formula. The theory is that the face skin is a self-drawn atlas, but this is unconfirmed.
   - 4592fec7 also logs `Texture inside a ... render target` and `overlaps a render target but is
     not taken from it: <reason>`. Use those lines from the next Madden log to chase the face and the
     jumbotron.
   - Suggested owner test: Surface sync on for Madden. It crashed at boot before the 16K protection
     fixes; it may work now and is the usual fix for black render-to-texture.
9. Mortal Kombat 9: reported crashing, no log yet.
   - Dead or Alive 5 Plus (PCSE00235): `std::bad_alloc` in `oaknut::CodeBlock` because the JIT pool
     (then 32) was exhausted. The game had 37 threads at boot, on an iPhone16,2 with iOS 27.2 and
     build v1.0.0. The pool is now 64, and newer builds also turn pool exhaustion into
     `SCE_KERNEL_ERROR_NO_MEMORY` for the game instead of a crash.
   - Madden face ("melting putty") in log 122cc30c: no `Texture inside`/`not taken from it` lines, so
     it is most likely a geometry problem (vertex/bone data), not render-to-texture. Untested
     candidates: facial bones in a uniform buffer region, vertex attribute formats, and Metal fast
     math. Quick owner test: Precise shader math on. The jumbotron also never overlapped a render
     target in that log.
   - 48268c90: the surface sync + high accuracy crash was a write to unallocated guest memory
     (0xFF000A0C). On iOS that page now gets zeroed memory instead of crashing. Madden's
     recommended settings are now Native buffer + surface sync on + high accuracy off; the owner
     reports surface sync boots with Native buffer. The face is still not fixed.
   - b2e01e04: a best-guess face fix, "Accurate CPU" (`set_ios_accurate_cpu`,
     game-fix key `accurate-cpu=on`, on for Madden). Dynarmic runs without the IR optimisations
     ConstProp, GetSetElimination and MiscIROpt; block linking, the return stack buffer and fast
     dispatch stay. The theory is that the CPU-side face animation math is mis-optimised.
     - It did not fix the face, so `accurate-cpu=on` was removed from Madden's fix. The mode
       still exists for other games. The next suspects are uniform buffer bone ranges and vertex
       formats. Precise shader math
     and high accuracy were tried; the effect on the face was not reported.
   - Earlier: Madden crashes with surface sync on (SIGTRAP from the memory handler). Since 14dc39ed the crash
     report names the faulting address (read/write, guest address or "outside guest memory"). A
     crash report from the new build is needed.
10. Unverified on a device: the pause feature, portrait unlock flow, Native buffer fixes, darker
   controls (all from 3–4 Nov).

---

## 7. Reading a user log fast

- **First lines:** `Vita3K v0.2.1 1-<commit>` tells you the build; then `Device:` and `OS:`.
- **`Game settings: …`** tells you the effective per-game settings (resolution, filter, memory
  mapping, async shaders, surface sync, CPU optimisations, V-Sync).
- **`Launching <ID>` / `Game started` / `Shutting down game` / `exited with code`** mark session
  boundaries.
- **`Motion sensors: screen rotation 0°`** means the phone was upright; 90° means landscape.
- **`count_device_lost` / `The GPU keeps failing`** means the GPU failed (Metal timeout or fault).
  Check the ~5 s silence before it.
- **`Could not wait for fences`** means a frame did not finish within 1 s (GPU stall).
- **`Watchdog: … frames, phone hot`** shows memory left and the frame counter; 0 for long means
  frozen.
- **`Unhandled write protected` / `Write to a protected host page`** points to a write-tracking
  problem (stale textures and buffers).
- **`Metal vertex layout check` / `Realigning vertex attributes`** marks odd vertex formats.
  Attribute format numbers: U8=0, S8=1, U16=2, S16=3, U8N=4, S8N=5, U16N=6, S16N=7, F16=8, F32=9.
- **`The GPU driver could not build a pipeline`** means Metal refused a shader; the line names the
  hashes.
- **Crash reports:** the first line says the reason (signal or uncaught exception). The backtrace
  names the Vita3K function.

### Useful one-liners
```sh
grep -F -e "|E|" -e "|W|" -e "|C|" vita3k.log | grep -v "open_dir\|open_file\|io_error" | cut -c16- | sed 's/0x[0-9A-Fa-f]*/X/g' | sort | uniq -c | sort -rn | head -40
grep -n "Launching\|Game settings\|rotation\|device lost\|GPU keeps\|exited" vita3k.log
```

---

## 8. Upstream

- `git fetch upstream master`; `git log HEAD..upstream/master` shows what is new.
- Cherry-pick small fixes. aca188ee (threads created during exit) was taken.
- Avoid the big CPU refactors (81085af7, d8329f2b) unless you can test.
- Vita3K's compatibility DB and issues live in `Vita3K/compatibility`. Issue 155 is P4G, 1328 is
  Madden, 177 is Gravity Rush.
