<div align="center">
  <div style="width:200px">
    <img src="images/image.jpeg" alt="Galvados" width="180">
  </div>

<h1>Galvados</h1>

![Status](https://img.shields.io/badge/status-active-brightgreen) ![Platform](https://img.shields.io/badge/platform-macOS-orange) ![Release](https://img.shields.io/github/v/release/frienkie/Galvados) ![Downloads](https://img.shields.io/github/downloads/frienkie/Galvados/total) ![License](https://img.shields.io/github/license/frienkie/Galvados)

<p><a href="README.md">简体中文</a> | <b>English</b> | <a href="README_ja.md">日本語</a></p>

<h5>A native Galgame / Visual Novel game library and Wine runtime manager built for macOS</h5>

The name <b>Galvados</b> is inspired by the Norman apple brandy <b>Calvados</b>, and is also an acronym for <b>G</b>algame <b>A</b>pp <b>L</b>ibrary, <b>V</b>inified for <b>A</b>pple <b>D</b>esktop <b>O</b>n <b>S</b>wift.

Built upon <a href="https://github.com/frankea/Whisky"><b>Whisky</b></a> and deeply customized for playing and managing visual novels on macOS.

</div>

## Tech Stack

- Swift

- SwiftUI

- AppKit

- Wine / Whisky Runtime & GPTK

- CoreText / Font Metric Normalization (`WineCJKFontNormalizer`)

## Features

- 🍷 **Wine Bottles Tailored for Visual Novels** - Deeply customized on top of the [Whisky](https://github.com/frankea/Whisky) architecture, specifically addressing common pain points of running Chinese and Japanese visual novels on macOS out of the box
- 📦 **Built-in Wine Runtime** - Ships with a pre-configured Wine runtime so you don't have to wrestle with low-level dependencies; initialize your environment quickly on first launch (currently bundled with Wine 11.0 stable)
- 🚀 **External GPTK Import Support** - Supports importing Apple Game Porting Toolkit (GPTK) externally to unlock the D3DMetal graphics backend and expand engine compatibility
- ⚙️ **4 Switchable Direct3D Graphics Backends** - Switch on demand between `D3DMetal`, `DXMT`, `DXVK`, and `WineD3D`, balancing performance for modern 3D engines with compatibility for legacy 2D engines
- 🔍 **Smart Executable Detection** - Automatically scans and identifies the main game executable and fetches game metadata
- 🔤 **Automatic CJK Font Metric Calibration** - Built-in `WineCJKFontNormalizer` automatically generates standalone metric-normalized fonts compliant with Windows typography standards (`tmInternalLeading == 0`), completely resolving long-standing [text overflow and clipping issues](https://forum.gamer.com.tw/C.php?bsn=60446&snA=2084) when running **AliceSoft** and other visual novel engines on macOS
- 💾 **Cross-Container Shared Saves** - Automatically maps common engine save directories (`Documents`, `Saved Games`, `AppData`, etc.) to a unified host directory, eliminating the hassle of manually migrating and backing up saves when switching or rebuilding bottles
- 🔄 **Seamless Bottle Upgrades & Refresh** - Automatically refreshes font symlinks and registry mappings via `WineBottleProvisioning` at game launch, keeping existing saves and configurations intact without deleting or rebuilding bottles
- 📚 **Native macOS Game Library Management** - Built with SwiftUI for a lightweight, fluid experience to organize and quickly launch your local visual novel collection
- 🌏 **Chinese & Japanese Locale Adaptation** - Easily manage bottle locale settings and font mappings with automatic locale detection for executables to eliminate garbled text (mojibake)
- 🎨 **Personalized Covers & Metadata Display** - Customize game icons, cover art, and launch arguments to create a clean desktop visual novel bookshelf
- 🛡️ **Enhanced Compatibility Mode Toggle** - Automatically fills in missing legacy Windows internal exports in Wine's built-in `winmm.dll` and uses graphics wrappers to resolve fullscreen input freezes
- 🧩 **Auto-Detect Required Runtimes Toggle** - Automatically detects missing DLLs and runtime libraries and installs them via Winetricks with one click, saving you from manual error troubleshooting and environment setup
- 🔊 **Audio Forwarding Toggle (Experimental)** - Automatically intercepts and forwards Wine's audio stream to dynamically follow the macOS default output device, completely fixing audio getting locked to the built-in speakers after system sleep/wake (requires audio recording permission; based on [Crossover-Sleep-Audio-fix](https://github.com/frienkie/Crossover-Sleep-Audio-fix))
- 🖥️ **Emulated Resolution Switching Toggle (Experimental)** - Enables native `EmulateModeset` to virtualize low-resolution mode switches and scale proportionally, fixing games shrinking into the top-left corner in fullscreen and mouse coordinate offsets (has known issues awaiting upstream Wine fixes)
- ✨ **Real-Time Super Resolution** - Choose between Standard, Native Retina, and Super Resolution display modes right in bottle settings, with built-in MetalFX, Anime4K, and ACNet algorithms to make older games and low-res artwork look sharper on Retina displays; supports live algorithm switching and an optional top-left FPS HUD overlay (requires Screen Recording permission)

### Graphics Backend Comparison (Runtime Modes)

| Graphics Backend | Translation Path | Primary Supported Versions | Highlights & Use Cases |
| :--- | :--- | :--- | :--- |
| **D3DMetal** | Direct3D → Metal | DX11 / DX12 | Apple's official GPTK translation layer (requires external GPTK import); ideal for newer DX11/12 engine titles (optimal efficiency) |
| **DXMT** | Direct3D → Metal | DX10 / DX11 | Open-source native Metal translation layer bypassing Vulkan overhead; lightweight and efficient, ideal for Unity and modern DX11 visual novel engines |
| **DXVK** | Direct3D → Vulkan | DX8 / DX9 / DX10 / DX11 | Mature ecosystem with well-balanced compatibility; ideal for most classic mid-to-late DX9–DX11 engines |
| **WineD3D** | Direct3D → OpenGL | DirectDraw / DX1–DX11 | Wine's native built-in backend with the broadest legacy API coverage; ideal for early 2D engines or as a fallback when other backends produce black screens or graphical artifacts |

### Cross-Container Global Save Directory Mapping (Shared SaveData)

Traditional Wine bottles store game saves separately inside each bottle's isolated `drive_c` virtual disk, preventing saves from being shared across bottles. Starting with v1.1.0, Galvados supports **Unified Save Directory Mapping**, redirecting common visual novel save locations to a single directory on your macOS host for one-time configuration, cross-bottle sharing, and easy backup.

By default, the following save directories are mapped to `~/Library/Application Support/Galvados/SharedSaves/` on the macOS host (customizable in settings):

| Windows Bottle Directory | Common Engines / Use Cases |
| :--- | :--- |
| `Documents` | Default save directory for the vast majority of commercial visual novels |
| `Saved Games` | Selected Artemis, KiriKiri, CatSystem2, and modern cross-platform ADV titles |
| `AppData / Roaming` | Mainstream engines such as Ren'Py, Artemis, TyranoScript, and NScripter |
| `AppData / Local` | Visual novels built on WebView |
| `AppData / LocalLow` | Visual novels built with the Unity engine |
| `ProgramData` (Optional toggle) | Certain older titles that write global unlock or activation data to the shared system directory |

### 🛡️ Enhanced Compatibility Mode

Many localization patches and MODs that rely on `winmm.dll` DLL hijacking (such as proxy DLLs generated by AheadLib) call `GetSystemDirectory` during initialization (`DllMain`) to load the original `winmm.dll` from the bottle's system directory and perform a non-null `GetProcAddress` self-check across its export table.

However, the 32-bit/64-bit `winmm.dll` built into standard Wine runtimes only exports 186 standard multimedia APIs, omitting `NotifyCallbackData` as well as legacy Windows internal / WOW32 symbols such as `WOW32DriverCallback` and `mci32Message`. As a result, these patches fail their self-check and terminate immediately with an error dialog.

When **Enhanced Compatibility Mode** is enabled, Galvados seamlessly provides these legacy internal exports while preserving full native multimedia functionality:
* **Patch-Free Direct Compatibility**: No need to manually hex-edit third-party translation patches or recompile proxy DLLs.
* **Per-Bottle On-Demand Isolation**: Takes effect only in bottles where the toggle is enabled, leaving other game environments untouched.

### ✨ Super Resolution

Many classic visual novels run at lower native resolutions (such as 800×600 or 1280×720) and can look soft when scaled up on a Mac Retina display. By selecting **Super Resolution** under Display Mode in bottle settings, Galvados sharpens and upscales the game window by 2× in real time across all graphics backends—including older 2D titles (requires macOS Screen Recording permission on first use).

| Algorithm | Look & Recommended Use |
| :--- | :--- |
| **MetalFX Spatial** | Powered by Apple MetalFX—fast, lightweight, and naturally balanced for everyday play |
| **Anime4K** | Tuned for anime line art and illustrations, keeping character sprites crisp and clean—great for most visual novels |
| **ACNet** | Smooths noise while keeping details gentle and clean—well suited for older, lower-resolution titles |

You can switch algorithms on the fly while a game is running to compare results immediately, and optionally turn on **Show Super Resolution HUD** to see the active algorithm, output resolution, and live FPS in the top-left corner.

## Screenshots

![Home](images/homepage.png)
![Game Details](images/gamepage.png)
![Settings](images/setting.png)

## Installation & Usage

### System Requirements

- **Operating System**: macOS 26.0 or later
- **Processor**: Apple Silicon (M1 or later)

### Installation Steps

1. Go to [Releases](https://github.com/frienkie/Galvados/releases) and download the latest `Galvados.dmg` (or `.zip`).
2. Drag `Galvados.app` into the **Applications** folder.
3. If macOS Gatekeeper blocks the app due to the lack of Apple notarization, run the following command in Terminal to clear the quarantine attribute, then launch it again:
   ```bash
   xattr -cr /Applications/Galvados.app
   ```

## Development & Contributing

Issues, feature requests, and Pull Requests are welcome! If you encounter compatibility or font rendering issues with specific engines (such as KiriKiri, BGI, AdvHD, etc.), please include the game title, engine type, and diagnostic logs in your report.

## How Enhanced Compatibility Mode Works

#### 1. Dual-Module WinMM Compatibility Forwarding Bridge

Many localization patches and MODs based on `winmm.dll` DLL hijacking (such as proxy libraries generated with AheadLib) use `GetSystemDirectory` during `DllMain` initialization to load `winmm.dll` from the bottle's system directory and validate every exported symbol via `GetProcAddress`.

However, the 32-bit/64-bit `winmm.dll` shipped in standard Wine only exports 186 regular multimedia functions—missing `NotifyCallbackData` between `GetDriverModuleHandle` and `OpenDriver`, along with 13+ legacy Windows internal / WOW32 exports such as `WOW32DriverCallback` and `mci32Message`—causing the patch's self-check to pop up an error and abort the process.

With **Enhanced Compatibility Mode** enabled, Galvados resolves this completely through a **built-in PE forwarding bridge** without introducing any proprietary Windows system binaries, while preserving 100% native macOS CoreAudio support:

* **Native Engine Copy (`winmb.dll`)**: Copies Wine's built-in 32-bit/64-bit `winmm.dll`, renames it with an equal-length name to `winmb.dll` (updating the PE export table module name accordingly), and deploys it to the bottle's `syswow64` and `system32` directories.
* **Minimal Native PE Bridge (`winmm.dll`, ~4 KB)**: Generates an open-source Native PE bridge module (without the `Wine builtin DLL` marker) in the bottle's system directory to split symbol routing:
  * **186 Standard Multimedia Functions**: Routed directly to `winmb.dll` with zero overhead via PE Export Forwarders (e.g., `winmb.timeGetTime`, `winmb.waveOutOpen`), ensuring BGM, voices, and sound effects run 100% through Wine's native macOS CoreAudio pipeline without audio loss.
  * **`NotifyCallbackData` and 13+ Legacy Symbols**: Pointed to safe no-op stubs inside the bridge module (always returning `0`), allowing the localization patch's full `GetProcAddress` symbol verification to pass seamlessly.

##### Complete Loading Chain (with Global `winmm=n,b` Override)

```mermaid
flowchart TD
    A["Game.exe Launches"] --> B["Loads patch / MOD winmm.dll from game directory"]
    B --> C["Patch calls LoadLibrary(#quot;C:\\windows\\system32\\winmm.dll#quot;)"]
    C --> D["Hits 4 KB bridge winmm.dll in bottle system directory"]
    D -->|Checks NotifyCallbackData & legacy symbols| E["Safe stub returns 0 (Verification passes)"]
    D -->|Calls actual multimedia & audio APIs| F["Export forwarder routes to winmb.dll (Wine CoreAudio works normally)"]

```

---

#### 2. Fixing Fullscreen Input Freeze in Legacy 2D / Direct3D 8 & 9 Engines

Some legacy 2D engines (such as Majiro and contemporaneous titles relying on DirectDraw / Direct3D 8 & 9) lose mouse or keyboard input after switching to fullscreen under Wine. This typically happens because the game invokes **Exclusive Fullscreen and display mode switching APIs**, causing Wine's windowing driver (such as macOS's `winemac.drv`) to lose input focus or stall during render surface transitions.

For these titles, graphics wrappers intercept legacy DirectDraw / D3D8 & 9 calls and convert them into modern borderless fullscreen:

1. **DirectDraw Games: Use `cnc-ddraw`**
   * Download `ddraw.dll` and `ddraw.ini` from `cnc-ddraw` and place them in the same directory as the game's main executable (`.exe`).
   * In `winecfg` under the **Libraries** tab, add an override for `ddraw` set to **Native, then Builtin**.
   * It automatically converts exclusive fullscreen into a modern borderless window with bilinear and integer scaling support.
2. **Direct3D 8/9 Games: Use `DxWrapper`**
   * Enhanced Compatibility Mode can prompt and authorize installing the appropriate x86 stub and `DxWrapper` configuration files based on static import analysis.

### Building from Source

Make sure you have the latest version of [Xcode](https://developer.apple.com/xcode/) and the corresponding macOS SDK installed.

1. Clone the repository:
   ```bash
   git clone [https://github.com/frienkie/Galvados.git](https://github.com/frienkie/Galvados.git)
   cd Galvados
   ```
2. Open the project in Xcode:
   ```bash
   open Galvados.xcodeproj
   ```
3. Select the `Galvados` scheme in Xcode and press `Command + R` to build and run.

## Acknowledgements

- **[Whisky (frankea/Whisky)](https://github.com/frankea/Whisky)** - The direct foundation of this project, providing the native macOS Swift + Wine architecture and runtime support

- **[WineHQ](https://www.winehq.org/)** - Providing the core compatibility layer for running Windows applications on Unix-like systems

- **[DXMT](https://github.com/3Shain/dxmt)** / **[DXVK](https://github.com/doitsujin/dxvk)** - Providing open-source Direct3D graphics translation layers

- **[Anime4K](https://github.com/bloc97/Anime4K)** / **[ACNetGLSL](https://github.com/TianZerL/ACNetGLSL)** - Providing open-source anime super-resolution shaders and weights

- **[VNDB](https://vndb.org/)** / **[Bangumi](https://bangumi.tv/)** - Visual novel communities and metadata ecosystems

Special thanks to the open-source community for its contributions to macOS gaming compatibility layers and CJK font rendering research!

## License

This project is developed based on [Whisky](https://github.com/frankea/Whisky) and is licensed under the **[GNU General Public License v3.0 (GPL-3.0)](LICENSE)**.

- Third-party open-source components (such as Wine, DXMT, DXVK, etc.) remain governed by their respective open-source licenses (LGPL-2.1, MIT, zlib/libpng, etc.), with all copyrights belonging to their original authors.
- This project **does not include or distribute** any proprietary Apple Game Porting Toolkit (GPTK / D3DMetal) files; users must obtain them directly from Apple's official channels and import them locally.
- This project **does not include or distribute** any game files; users must purchase and download games through legitimate official channels.

## Star History

<a href="https://www.star-history.com/?repos=frienkie%2FGalvados&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&legend=top-left" />
 </picture>
</a>
