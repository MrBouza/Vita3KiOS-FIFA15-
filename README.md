<p align="center">
  <img src="dist/altstore/icon.png" width="128" alt="Hinoki icon">
</p>

<h1 align="center">Hinoki</h1>

<p align="center">
  <b>PS Vita and Nintendo 3DS emulation for iPhone and iPad.</b><br>
  <a href="https://github.com/Vita3K/Vita3K">Vita3K</a> and <a href="https://github.com/azahar-emu/azahar">Azahar</a> in one native iOS app, with JIT on iOS 26.<br>
  <sub>Formerly Vita3KiOS. Hinoki (檜) is the Japanese cypress.</sub>
</p>

<p align="center">
  <a href="../../releases/latest"><img src="https://img.shields.io/github/v/release/oledz-i/Hinoki?include_prereleases&label=release&color=6c5ce7" alt="Latest release"></a>
  <a href="../../actions/workflows/ios.yml"><img src="https://img.shields.io/github/actions/workflow/status/oledz-i/Hinoki/ios.yml?branch=main&label=build" alt="Build status"></a>
  <img src="https://img.shields.io/badge/iOS-16%2B-0a84ff" alt="iOS 16+">
  <img src="https://img.shields.io/badge/systems-PS%20Vita%20%C2%B7%203DS-ff7a59" alt="PS Vita and 3DS">
  <img src="https://img.shields.io/badge/license-GPL--2.0--or--later-lightgrey" alt="GPL-2.0-or-later">
  <a href="https://oledz-i.github.io/Hinoki/"><img src="https://img.shields.io/badge/website-hinoki-22392E" alt="Website"></a>
  <a href="https://discord.gg/qSRVgWz4q"><img src="https://img.shields.io/badge/Discord-join-5865F2?logo=discord&logoColor=white" alt="Join the Discord"></a>
  <a href="https://ko-fi.com/Oledz"><img src="https://img.shields.io/badge/Ko--fi-support%20Hinoki-ff5e5b?logo=ko-fi&logoColor=white" alt="Support on Ko-fi"></a>
</p>

<p align="center">
  <img src="dist/readme/hero.jpg" alt="Hinoki: one library for PS Vita and 3DS games, a 3DS game with PS Vita style controls, and the mod catalog" width="100%">
</p>

<p align="center">
  <img src="dist/readme/features.jpg" alt="The PS Vita home screen, upright 3DS play, and screen size and dead zone settings" width="100%">
  <br><sub><i>Interface mockups. The games and mods shown are made up, not real titles.</i></sub>
</p>

---

## Two systems, one app

Every game you add lands in one library, and Hinoki starts the right emulator for it. Settings, controllers, the performance overlay, play time, compression and the mod catalog work the same way on both sides.

### PS Vita

|  |  |
|---|---|
| 🎮 **Full Vita3K core** | The same CPU recompiler, GXM → Vulkan renderer (via MoltenVK) and HLE as desktop Vita3K, kept in sync with upstream, plus compatibility fixes from Vita3K-Plus. |
| 🫧 **Vita home screen** | Glossy bubbles, a LiveArea for every game (artwork and details from the game itself), a top bar with recent games, 12 animated backgrounds and firmware themes. The classic library is one tap away. |
| 📦 **Installs everything** | `.pkg`, `.vpk`, `.zip`, dumped folders and Vitamin dumps, including **updates and DLC**. A zip full of `.pkg`s installs in the right order: game → update → DLC. Updates don't ask for a zRIF. |
| 🛠 **Per-game everything** | Settings, community **patches**, **cheats** (VitaCheat database built in), **mods** (rePatch layout), updates & DLC and save backups, all from one sheet. |
| 🚀 **Performance options** | 60 FPS mode, Fast CPU, upscaling up to 4×, an experimental widescreen mode, background shader compilation and a shader cache kept between sessions. |

### Nintendo 3DS

|  |  |
|---|---|
| 🎮 **Azahar core** | The Citra-derived Azahar emulator, built as its own library with dynarmic JIT and a Vulkan renderer. Plays `.3ds`/`.cci`, `.cia`, `.cxi` and `.3dsx`, and installs CIA updates and DLC. |
| ⚡ **New 3DS clock boost** | New 3DS games get the faster CPU automatically. When a game still runs below full speed and the phone has room, Hinoki raises the emulated clock step by step, keeps a step only if it actually helps, and steps back down when it doesn't (loading screens are ignored). |
| 🖥 **Screen layouts** | Hinoki's own layout, side by side, top screen only or upright, with **adjustable screen sizes** for the top and touch screens. Upscaling up to 9×, texture filters (xBRZ, ScaleForce, Anime4K, MMPX) and custom textures. |
| 🕹 **Three control layouts** | Hinoki, Classic, or **PS Vita style** (D-pad and stick on the left, face buttons and C-stick on the right). New 3DS games get the C-stick and ZL/ZR. Switch layouts from the game menu while playing. |
| 💾 **Save states and cheats** | Save states, Gateway cheats, fast forward, and **LayeredFS mods** (`romfs`/`exefs` folders, with texture packs added automatically). |
| 🔑 **Your keys stay yours** | No keys are included. Add `aes_keys.txt` and `seeddb.bin` from your own console to play encrypted games. |

### Both systems

|  |  |
|---|---|
| 🧩 **Mod library** | A built-in catalog of hand-picked mods, fan translations and patches for all three systems, with the newest release fetched straight from each project. One tap installs it into the right game; xdelta patches open in the patcher with the file they expect. The lists ([`mods.json`](dist/mods.json), [`library.json`](dist/library.json)) update without a new release. |
| 🩹 **Patcher** | Patch a game file on the device with an **xdelta, IPS, UPS or BPS** patch (Settings → Patch a game file): Hinoki writes the patched file, checks it (UPS and BPS checksums too), and can add it to the library or share it. |
| 🗜 **`.7z` support** | Mods packed as `.7z` install just like zips, on both systems. |
| ⚡ **JIT on iOS 26** | Through StikDebug's `universal.js` (from Tsubomi), or with one tap: **Enable JIT** opens StikDebug (or StosDebug / TrollStore) with everything filled in. |
| 🧠 **RAM helpers** | Helper processes lend their memory to the game, so big games fit on phones with less RAM (optional, Settings → Memory, with a RAM checker). |
| 🌡 **Keeps cool** | *Keep the phone cool* (on by default) keeps background work off the top CPU clocks and eases off at the first sign of warmth, before iOS reports the phone as hot. |
| 🎯 **Controls your way** | Drag and pinch the touch controls into your own layout (with an optional **snap-to-grid**), up to **10 macro buttons** shared by every game or **per game**, adjustable **stick dead zones** with a live tester (touch sticks and controllers), and an optional touch reach that never steals taps meant for the 3DS touch screen. Any MFi, Xbox, PlayStation or Switch controller works, with remapping. |
| 📊 **Performance overlay** | FPS, frame time, CPU, memory, thermals, battery, resolution (and on 3DS, the CPU clock). Move it anywhere on its own, apart from the other controls. |
| ⏱ **Play time** | Counted for every game on both systems and kept across app updates, along with the order of your recent games. |
| 🗜 **Game compression** | Shrink a game and keep playing it: Vita games are packed file by file, 3DS games use Azahar's compressed formats. Decompress brings everything back. |
| 💾 **External storage** | Keep games on a USB-C SSD, thumb drive or SD reader. |
| 🔄 **Updates in the app** | Hinoki finds new releases on its own and hands them to LiveContainer, TrollStore, SideStore or AltStore to install over the current copy, keeping games and saves. |
| 🩺 **Crash reports** | If a game crashes, the next launch shows what happened. **Report a problem** bundles the logs, crash report, device and settings into one file for the Discord. |
| ✅ **Knows your games** | Games with known issues get recommended settings automatically from an online fixes list ([`dist/game-fixes.txt`](dist/game-fixes.txt)). |
| 🌍 **In your language** | English, Spanish, French, German, Italian, Brazilian Portuguese, Simplified Chinese and Japanese. |

## Games running on Hinoki

Screenshots from a real iPhone, with the games running in Hinoki.

<table>
  <tr>
    <td width="50%" align="center">
      <img src="dist/readme/games/persona-4-golden.jpg" alt="Persona 4 Golden running in Hinoki" width="100%"><br>
      <b>Persona 4 Golden</b><br>
      <sub>PS Vita · <code>PCSE00120</code></sub>
    </td>
    <td width="50%" align="center">
      <img src="dist/readme/games/madden-nfl-13.jpg" alt="Madden NFL 13 running in Hinoki" width="100%"><br>
      <b>Madden NFL 13</b><br>
      <sub>PS Vita · <code>PCSE00084</code></sub>
    </td>
  </tr>
  <tr>
    <td width="50%" align="center">
      <img src="dist/readme/games/danganronpa-v3.jpg" alt="Danganronpa V3: Killing Harmony running in Hinoki" width="100%"><br>
      <b>Danganronpa V3: Killing Harmony</b><br>
      <sub>PS Vita · <code>PCSE01100</code></sub>
    </td>
    <td width="50%" align="center">
      <img src="dist/readme/games/new-super-mario-bros-2.jpg" alt="New Super Mario Bros. 2 Gold Edition running in Hinoki" width="100%"><br>
      <b>New Super Mario Bros. 2 Gold Edition</b><br>
      <sub>Nintendo 3DS · <code>0004000000137E00</code></sub>
    </td>
  </tr>
</table>

---

## Requirements

- iPhone or iPad with an **A12 chip or newer**, on **iOS 16 or later** (iOS 16 support is experimental)
- A way to sideload an unsigned `.ipa`: AltStore, SideStore, LiveContainer or TrollStore
- JIT: [StikDebug](https://github.com/StephenDev0/StikDebug) or the built-in JIT on iOS 17.4 and later; on iOS 16, SideStore, AltStore with AltServer (AltJIT), Jitterbug, TrollStore's "Open with JIT" or LiveContainer
- Your own PS Vita firmware and game dumps, and for encrypted 3DS games, the keys from your own console

## Install

**AltStore / SideStore** (in-app updates). Add this source:

```
https://raw.githubusercontent.com/oledz-i/Hinoki/main/dist/altstore/source.json
```

**LiveContainer, TrollStore or another signer.** Download `Hinoki-<version>.ipa` from [Releases](../../releases/latest).

New versions install over old ones and keep your games and saves.

## Enabling JIT

Vita3K translates game code while it runs, so it needs JIT. Without JIT, games won't start, and the app tells you so.

**iOS 26 on A15/M2 or newer (iPhone 13 and later).** You need StikDebug's `universal.js` script:

- **LiveContainer:** long-press Hinoki → Settings → turn on **Launch with JIT** and set **JIT Launch Script** to `universal.js`. In LiveContainer's settings, choose StikDebug as the JIT enabler.
- **Installed directly:** in StikDebug, assign `universal.js` to Hinoki and enable JIT.

**One tap:** if JIT is off, tap **JIT off · Enable** in the status bar (or **Settings → JIT → Enable JIT**). Hinoki opens StikDebug with its bundle ID (inside LiveContainer, its process) and, where StikDebug needs one, its own JIT script, then keeps running in the background until the debugger attaches.

The status pill turns green (**JIT ready**) once Hinoki has set up its JIT memory.

**iOS 17.4–18, or older chips.** Enabling JIT in StikDebug, or LiveContainer's "Launch with JIT", is enough.

**iOS 16 (experimental).** StikDebug and the built-in JIT need iOS 17.4, so enable JIT from the app that installed Hinoki: SideStore (My Apps → press and hold Hinoki → Enable JIT), AltStore with AltServer (AltJIT), Jitterbug, TrollStore's "Open with JIT", or LiveContainer. Hinoki notices JIT by itself.

## Getting started

1. **Firmware.** For PS Vita games, download the Vita firmware (`PSVUPDAT.PUP`) and fonts (`PSP2UPDAT.PUP`) from PlayStation's site. Tap **+** → **Files** and pick them.
2. **Games.** Use the same **+** button for `.vpk`, `.pkg`, `.zip` or a dumped game folder. You can also share a file to Hinoki (**Open in Hinoki** in Files or Safari), or drop files into **Files → On My iPhone → Hinoki → Import**.
3. **Updates & DLC.** Install the game first, then its update and DLC `.pkg`s, one at a time or together in a zip or folder. Hinoki sorts them so the game always goes in first.
4. **3DS games.** Add `.3ds`/`.cci`, `.cia`, `.cxi` or `.3dsx` files with the same **+** button. Decrypted dumps play right away; for encrypted ones, add `aes_keys.txt` (and `seeddb.bin` if you have it) in **Settings → Nintendo 3DS → Keys**.

**zRIF licences.** Game and DLC `.pkg`s need their zRIF. Hinoki asks for it, or you can put a `.zrif` text file with the same name next to the `.pkg`. Updates use the base game's licence and don't ask.

Long-press a game for its settings, patches, cheats, mods, updates & DLC, and save backups. **Add to Home Screen…** in the same sheet copies a launch link and walks you through making a Home Screen icon with Shortcuts.

### Patches, cheats and mods

- **Mod library** (**Settings → Mod library**, or **Mods** in a game's menu): browse mods for all three systems, filter for the ones that make a game run better, see the newest version, and install it into the game in one tap. Entries that need a manual step link to the project's page instead.

- **Patches** come from the community [vita3k-patches](https://github.com/Vita3K/vita3k-patches) list: 60 FPS, resolution and bug-fix patches. Download the list once (**Settings → Patches**, or from any game's sheet), then switch each patch on or off. Patches apply the next time the game starts. Each game shows only the patches that exist for it.
- **Cheats** use the VitaCheat `.psv` format. The community database is built in, and you can import your own.
- **Vita mods** use the rePatch layout (`ux0:rePatch/<TITLEID>`), so most mods work unchanged. Install them from a `.zip` or `.7z` in the game's sheet.
- **3DS mods** use LayeredFS (`romfs` and `exefs` folders), installed from a `.zip` or `.7z` in the game's sheet. Texture packs inside a mod are copied over and custom textures switched on for that game.
- **xdelta, IPS, UPS and BPS patches** (fan translations and the like) go through **Settings → Patch a game file**. A patch is made for one exact file: same game, version, region and format (a `.cci` and a `.cia` of the same game are different files).

### External storage

Go to **Settings → Storage → Choose folder or drive…** to keep games, saves and firmware on an external drive or any folder the Files app can reach. If you already have a desktop Vita3K folder (with `ux0` inside), copy it over and pick it. If the drive isn't connected at launch, Vita3K falls back to the device's storage and tells you.

## Performance tips

- **Start with the defaults.** Most games run best at native resolution with background shader compilation on.
- **60 FPS mode** and **60 FPS patches** double the frame rate of 30 FPS games when the patch list has one for your game. Use one or the other, not both.
- **Fast CPU** trades some floating-point accuracy for speed. It helps CPU-heavy games, but switch it off if a game misbehaves.
- **Upscaling** costs GPU time. Try 1.5× or 2× on Pro models, and keep an eye on the thermals line in the overlay.
- **Low Power Mode** and a hot iPhone slow games down a lot. The library tells you when either is the case.
- **Keep the phone cool** is on by default. If the phone still gets warm, it steps FSR, Bicubic and FXAA down to Bilinear until it cools; that's expected.
- **RAM helpers** (Settings → Memory) help on phones with 4 GB or less. Inside LiveContainer they need LiveContainer 3.8.13 or newer.
- **3DS: New 3DS games** start with the faster CPU, and the clock boost raises it further only when it helps. If a game stutters, try async shader compilation and keep upscaling at 2×.
- **First runs** stutter while shaders compile. The cache is saved, so the second session is smoother.

## Known issues

- Check [Hinoki's compatibility list](https://oledz-i.github.io/Hinoki/compat.html), where players report how games run on iPhone and iPad (and [add your own report](https://oledz-i.github.io/Hinoki/report.html)). Upstream [Vita3K's list](https://vita3k.org/compatibility.html) is a good guide too.
- Some Vita games are affected by upstream Vulkan renderer bugs.
- 3DS compatibility follows Azahar. Heavy New 3DS games can still run below full speed on older iPhones.
- iOS can close the app under heavy memory pressure. Close other apps before demanding games.

Send `vita3k.log` (PS Vita) or the 3DS log (**Settings → About → Share log**) when you report a problem, on the [Discord](https://discord.gg/qSRVgWz4q) or in [Issues](../../issues).

## Building

CI builds every push on GitHub Actions ([`ios.yml`](.github/workflows/ios.yml)). CMake generates an Xcode project, `xcodebuild` builds it unsigned, and the app is packaged as an IPA. Repeat builds take about 6 minutes, because vcpkg packages, CMake checks and compiled objects are cached.

To build locally on a Mac with Xcode 26 and a bootstrapped [vcpkg](https://github.com/microsoft/vcpkg):

```sh
git clone --recursive https://github.com/oledz-i/Hinoki
cd Hinoki
VCPKG_ROOT=/path/to/vcpkg bash .ci/build-ios.sh artifacts
```

**Releasing.** Actions → iOS → *Run workflow* with a version number, or push a `v1.2.3` tag. The IPA is attached to a GitHub Release and the AltStore / SideStore source is updated automatically.

The iOS code lives in `vita3k/ios/`: the app target, SwiftUI frontend, C bridge to the core, JIT, the on-device patcher (`patcher/`) and the 3DS side (`n3ds/`, with Azahar built as a separate library in `n3ds/azahar`). The dynarmic JIT patch is in `vita3k/ios/patches/` and is applied at configure time.

## Support

**Need help or found a bug?** Join the **[Discord](https://discord.gg/qSRVgWz4q)**. When reporting a problem, say which game and where it broke, and attach the crash report and `vita3k.log` (**Settings → About → Share log**).

If Hinoki is useful to you, you can buy me a coffee on **[Ko-fi](https://ko-fi.com/Oledz)**. Thank you!

<a href="https://ko-fi.com/Oledz"><img src="https://ko-fi.com/img/githubbutton_sm.svg" alt="Support me on Ko-fi"></a>

## Credits

- **[Vita3K](https://github.com/Vita3K/Vita3K)** and its contributors: the emulator this app is built on. Please support the upstream project.
- **[Azahar](https://github.com/azahar-emu/azahar)** (from Citra) and its contributors: the Nintendo 3DS emulator behind the 3DS side, built as a separate library (`vita3k/ios/n3ds/azahar`). GPL.
- **[Eden](https://git.eden-emu.dev/eden-emu/eden)** (from yuzu) and its contributors: the Nintendo Switch emulator behind the Switch side, built from **[eden-ios](https://github.com/kiddreads/eden-ios)** by **kiddreads** as a separate library (`.ci/eden`). GPL.
- **[Tsubomi](https://github.com/125hz/Tsubomi)** by **125hz**: the iOS 26 JIT implementation and JIT region pool, guest memory pre-reservation, the iOS audio session setup and the high-density game window.
- **[MrBouza](https://github.com/MrBouza)**: fixed FSR on iOS (PR #1), the on-screen keyboard for game text input (PR #2), game audio after switching apps (PR #3), fewer JIT caches on low-memory devices (PR #4), the widescreen mode (PR #5) the in-game performance overlay switch (PR #6), the crash with a .pkg in Import (PR #22), questions before a cloud save is replaced (PR #23), the pairing file as a copy (PR #24), 120 Hz output (PR #25) and automatic checkpoints (PR #26), and fixed the 16 MB JIT cache limit.
- **MeloNX** by **Stossy11**: the RAM helper approach (memory lent by helper processes) and the one-tap JIT enabler links.
- **[Vita3K-Plus](https://github.com/nckstwrt/Vita3K-Plus)** by **nckstwrt**: many game compatibility fixes (graphics, audio, saves, timing) ported from this Vita3K fork. Also GPL.
- **[xdelta3](https://github.com/jmacd/xdelta)** by Joshua MacDonald (the patcher), **[XZ Utils](https://github.com/tukaani-project/xz)** (liblzma), **[7-Zip / LZMA SDK](https://www.7-zip.org/sdk.html)** by Igor Pavlov (`.7z` support), and **[zstd](https://github.com/facebook/zstd)**.
- The modders and translators whose work is listed in the mod library. The library links to their work. For Switch that is mostly **[KeatonTheBot](https://github.com/Kenji-NX/switch-pchtxt-mods)** and **[StevensND](https://github.com/StevensND/switch-port-mods)**. The PS Vita frame rate patches are the values of **[VitaGrafix's list](https://github.com/Electry/VitaGrafixPatchlist)** by **Electry** and contributors, written in Vita3K's format.
- **[dynarmic](https://github.com/merryhime/dynarmic)** and **oaknut** by merryhime, **[MoltenVK](https://github.com/KhronosGroup/MoltenVK)**, **[SDL](https://github.com/libsdl-org/SDL)**, and the other libraries in `external/`.

## Legal

Hinoki doesn't include any games, firmware or keys. Only use content you dumped from hardware you own. This project isn't affiliated with or endorsed by Sony Interactive Entertainment or Nintendo. "PlayStation", "PS Vita" and "Nintendo 3DS" are trademarks of their respective owners. 3DS keys are never included: encrypted 3DS games are decrypted only with keys dumped from your own console.

Licensed under the GNU General Public License v2 or later, like Vita3K. See [COPYING.txt](COPYING.txt).
