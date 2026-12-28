<div align="center">
  <div style="width:200px">
    <img src="images/image.jpeg" alt="Galvados" width="180">
  </div>

<h1>Galvados</h1>

![Status](https://img.shields.io/badge/status-active-brightgreen) ![Platform](https://img.shields.io/badge/platform-macOS-orange) ![Release](https://img.shields.io/github/v/release/frienkie/Galvados) ![Downloads](https://img.shields.io/github/downloads/frienkie/Galvados/total) ![License](https://img.shields.io/github/license/frienkie/Galvados)

<p><b>简体中文</b> | <a href="README_en.md">English</a> | <a href="README_ja.md">日本語</a></p>

<h5>一个专为 macOS 打造的原生 Galgame / 视觉小说游戏库与 Wine 运行管理工具</h5>

名称 <b>Galvados</b> 化用自法国诺曼底苹果白兰地 <b>Calvados</b>，同时也是 <b>G</b>algame <b>A</b>pp <b>L</b>ibrary, <b>V</b>inified for <b>A</b>pple <b>D</b>esktop <b>O</b>n <b>S</b>wift 的首字母缩写

本项目基于 <a href="https://github.com/frankea/Whisky"><b>Whisky</b></a> 开发，针对 macOS 视觉小说游玩与管理体验进行深度定制

</div>

## 技术栈

- Swift

- SwiftUI

- AppKit

- Wine / Whisky Runtime & GPTK

- CoreText / 字体度量规范化（`WineCJKFontNormalizer`）

## 功能特性

- 🍷 **专为视觉小说调校的 Wine 容器** - 基于 [Whisky](https://github.com/frankea/Whisky) 架构深度定制，针对 macOS 运行中日文 Galgame 的常见痛点专项适配，开箱即用
- 📦 **内置 Wine 运行库** - 集成预配置的 Wine 运行库，无需手动折腾底层依赖，首次启动即可快速完成环境初始化（当前Wine运行库使用11.0 stable）
- 🚀 **支持外部导入 GPTK** - 支持从外部导入 Apple Game Porting Toolkit（GPTK），解锁 D3DMetal 图形后端并扩展引擎兼容能力
- ⚙️ **4 种 Direct3D 图形后端切换** - 支持在 `D3DMetal`、`DXMT`、`DXVK` 与 `WineD3D` 之间按需切换，兼顾现代 3D 引擎性能与老旧 2D 引擎兼容性
- 🔍 **智能程序识别** - 自动扫描并智能识别游戏的主执行程序，爬取游戏相关信息
- 🔤 **CJK 字体度量自动校准** - 内置 `WineCJKFontNormalizer`，自动生成符合 Windows 排版标准（`tmInternalLeading == 0`）的独立度量字体，彻底解决 macOS 下运行 **AliceSoft**等视觉小说引擎时长期存在的[文字溢出与裁切问题](https://forum.gamer.com.tw/C.php?bsn=60446&snA=2084)
- 💾 **跨容器共享存档** - 自动将各引擎常用的 Documents、Saved Games 与 AppData 等用户目录统一映射至主机，免去切换或重建容器时手动迁移与备份存档的繁琐操作 
- 🔄 **无感容器升级与刷新** - 通过 `WineBottleProvisioning`在启动游戏时自动刷新字体软链接与注册表映射，无需删除重建容器即可保留原有存档与配置
- 📚 **原生 macOS 游戏库管理** - 基于 SwiftUI 构建，轻量流畅，支持集中收纳与快速启动本地视觉小说作品
- 🌏 **中日文运行环境适配** - 便捷管理容器区域设置（Locale）与字体映射，自动检测程序适配区域，解决游戏乱码问题（**⚠️注意：自动检测程序区域功能根据汉化方案不同，可能存在检测错误导致无法打开游戏，如果出现这种情况请手动选择正确的语言地区。**）
- 🎨 **个性化封面与信息展示** - 支持管理游戏图标、封面与启动参数，打造整洁的桌面端视觉小说书架
- 🛡️ **增强兼容模式开关** - 自动补齐 Wine 内置 winmm.dll 缺失的早期 Windows 内部导出符号，使用图形包装器劫持解决全屏无响应问题
- 🧩 **自动检测所需运行库开关** - 一键自动检测游戏缺失的 DLL 与运行库并调用 Winetricks 一键补全，免去手动排查报错与配置环境的繁琐操作
- 🔊 **音频转发开关（试验性）** - 自动接管并转发 Wine 音频流以实时跟随系统默认输出，彻底解决系统休眠唤醒后声音锁死在内置扬声器的问题（请求录音权限）(修复原理来自[Crossover-sleep-Audio-fix](https://github.com/frienkie/Crossover-Sleep-Audio-fix))
- 🖥️ **模拟解析度切换开关（试验性）** - 启用原生 EmulateModeset 虚拟化低分辨率切换并自动等比放大，解决游戏全屏缩在左上角及鼠标坐标偏移问题（存在已知问题，待上游Wine修复）
- ✨ **实时画面超分辨率** - 在容器设置中支持标准、原生 Retina 与实时超分三种显示模式，内置 MetalFX、Anime4K 与 ACNet 算法，可让老游戏与低分辨率立绘在 Retina 屏幕上更清晰锐利，并支持游戏内热切换算法与左上角 HUD 帧率显示（需授予屏幕录制权限）

### 图形后端对照（运行模式）

| 图形后端 | 转换路径 | 主要支持版本 | 特点与适用场景 |
| :--- | :--- | :--- | :--- |
| **D3DMetal** | Direct3D → Metal | DX11 / DX12 | Apple GPTK 官方转换层（需外部导入 GPTK）；适合新一代 DX11/12 引擎作品（效率最优） |
| **DXMT** | Direct3D → Metal | DX10 / DX11 | 开源 Metal 原生转换层，绕过 Vulkan 额外开销，轻量高效；适合 Unity 及现代 DX11 视觉小说引擎 |
| **DXVK** | Direct3D → Vulkan | DX8 / DX9 / DX10 / DX11 | 生态成熟、兼容性均衡；适合绝大多数中后期 DX9～DX11 经典引擎作品 |
| **WineD3D** | Direct3D → OpenGL | DirectDraw / DX1～DX11 | Wine 原生内置后端，对旧版接口支持最全；适合早期 2D 老引擎或在其余后端出现黑屏、花屏时作为兜底方案 |

### 跨容器全局存档目录映射（Shared SaveData）

传统 Wine 容器（Bottle）默认将游戏存档分散保存在各自独立的 `drive_c` 虚拟盘中，不同容器的存档是互相隔离的。Galvados v1.1.0 现已支持**统一存档目录映射**，将各引擎常用的 Galgame 存档目录集中映射到 macOS 主机统一路径，实现一次配置、全容器共享与安全备份。
默认将以下存档目录集中映射到 macOS 主机的 `~/Library/Application Support/Galvados/SharedSaves/`，支持自定义修改。
| Windows 容器目录 | 常见适用引擎 / 场景 |
| :--- | :--- |
| `Documents` | 绝大多数商业 Galgame 的默认存档目录 |
| `Saved Games` | 部分 Artemis、KiriKiri、CatSystem2、现代跨平台 AVG|
| `AppData / Roaming` | Ren'Py、Artemis、TyranoScript、NScripter 等主流引擎 |
| `AppData / Local` | 基于 WebView 开发的视觉小说 |
| `AppData / LocalLow` | 基于 Unity 引擎制作的视觉小说 |
| `ProgramData`（可选开关）| 部分将全局解锁或激活信息写入公共目录的古老作品 |

### 🛡️ 增强兼容模式

部分依赖 `winmm.dll` 劫持注入的汉化包与 MOD 补丁（如使用 AheadLib 生成的代理库），在初始化（`DllMain`）时会通过 `GetSystemDirectory` 加载容器系统目录下的原版 `winmm.dll`，并对其导出表执行逐项 `GetProcAddress` 非空自检。

然而，当前 Wine 运行库内置的 32/64 位 `winmm.dll` 仅导出了 186 个常规多媒体接口，缺失了 `NotifyCallbackData` 以及 `WOW32DriverCallback`、`mci32Message` 等早期 Windows 内部 / WOW32 遗留符号，导致补丁触发自检失败并直接弹窗终止进程。

开启**增强兼容模式**后，Galvados 将在保持原生多媒体功能完整的同时，无感补齐上述历史内部导出符号：
* **免改包直连**：无需手动对第三方汉化补丁执行十六进制改串或重新编译代理 DLL。
* **容器级按需隔离**：仅在勾选开启的容器内生效，避免影响无需兼容补丁的其他游戏环境。

### ✨ 画面超分辨率

很多经典视觉小说原生分辨率偏低（例如 800×600 或 1280×720），在 Mac 的 Retina 屏幕上直接放大容易发糊。在容器设置的「显示模式」中选择**超分辨率**后，Galvados 会在游戏画面上实时进行 2 倍清晰化放大，所有图形后端和老式 2D 游戏都能直接使用（首次开启需授予系统「屏幕录制」权限）。

| 超分算法 | 画面风格与推荐场景 |
| :--- | :--- |
| **MetalFX Spatial** | 苹果原生加速，速度快、观感自然平衡，适合大多数游戏日常使用 |
| **Anime4K** | 专为二次元线条与插画优化，立绘轮廓更利落清晰，适合绝大多数视觉小说 |
| **ACNet** | 细节与降噪表现更柔和干净，适合年代较早、分辨率更低或带有压缩噪点的老作品 |

开启后还支持在游戏运行中随时切换不同算法实时对比效果，也可勾选**显示超分辨率 HUD**，在画面左上角查看当前算法、输出分辨率与实时帧率。

## 截图

![主页](images/homepage.png)
![游戏详情](images/gamepage.png)
![设置](images/setting.png)

## 安装与使用

### 系统要求

- **操作系统**：macOS 26.0 或更高版本
- **处理器**：Apple Silicon（M1 及以上）

### 安装步骤

1. 前往 [Releases](https://github.com/frienkie/Galvados/releases) 下载最新版本的 `Galvados.dmg`（或 `.zip`）。
2. 将 `Galvados.app` 拖入「应用程序（Applications）」文件夹。
3. 若因未进行开发者公证触发 macOS 安全拦截，可在终端运行以下命令解除隔离属性后再次打开：
   ```bash
   xattr -cr /Applications/Galvados.app
   ```

## 开发与贡献

欢迎提交 Issue、功能建议和 Pull Request。如遇到特定引擎（如 KiriKiri、BGI、AdvHD 等）的兼容性或字体渲染问题，欢迎附上游戏名称、引擎类型与诊断日志反馈。
## 增强兼容模式原理
#### 一、WinMM 双模块兼容转发桥接

许多基于 `winmm.dll` 劫持注入的汉化包与 MOD 补丁（如使用 AheadLib 生成的代理库），在 `DllMain` 初始化阶段会通过 `GetSystemDirectory` 加载容器系统目录下的 `winmm.dll`，并对其导出表执行逐项 `GetProcAddress` 非空自检。

然而，标准 Wine 运行库内置的 32/64 位 `winmm.dll` 仅导出了 186 个常规多媒体接口，在 `GetDriverModuleHandle` 与 `OpenDriver` 之间缺失了 `NotifyCallbackData`，同时也未导出 `WOW32DriverCallback`、`mci32Message` 等 13+ 个早期 Windows 内部 / WOW32 遗留符号，导致补丁自检直接弹窗终止进程。

开启**增强兼容模式**后，Galvados 无需引入任何闭源外部 Windows 系统文件，直接通过**内置 PE 转发桥接**彻底解决该问题，同时 100% 保留 macOS CoreAudio 原生音频支持：

* **原生引擎副本（`winmb.dll`）**：将 Wine 运行库内置的 32/64 位 `winmm.dll` 复制并等长重命名为 `winmb.dll`（同步修改 PE 导出表模块名），部署至容器的 `syswow64` 与 `system32` 目录。
* **极简原生 PE 桥接库（`winmm.dll`，约 4 KB）**：在容器系统目录生成不含 `Wine builtin DLL` 标记的开源 Native PE 桥接模块，实现接口分流：
  * **186 个标准多媒体函数**：通过 PE 导出表转发器（Export Forwarder，如 `winmb.timeGetTime`、`winmb.waveOutOpen`）零开销直通 `winmb.dll`，确保 BGM、语音与音效 100% 走 macOS CoreAudio 原生链路，不丢任何声音。
  * **`NotifyCallbackData` 及 13+ 个历史遗留符号**：指向桥接模块内的安全空桩（Stub，恒返回 `0`），使汉化补丁的 `GetProcAddress` 全量符号校验一次性通过。

##### 完整加载链路闭环（配合全局 `winmm=n,b` 覆写）

```mermaid
flowchart TD
    A["Game.exe 启动"] --> B["加载游戏目录下的汉化 / MOD 补丁 winmm.dll"]
    B --> C["补丁调用 LoadLibrary(#quot;C:\\windows\\system32\\winmm.dll#quot;)"]
    C --> D["命中容器系统目录的 4 KB 桥接版 winmm.dll"]
    D -->|校验 NotifyCallbackData 等遗留符号| E["安全空桩返回 0（校验通过）"]
    D -->|调用实际多媒体与音频 API| F["导出表转发至 winmb.dll（Wine CoreAudio 正常发声）"]

```

---

#### 二、老式 2D / Direct3D 8·9 引擎全屏无响应修复

部分老式 2D 引擎（如 Majiro 引擎以及同期依赖 DirectDraw / Direct3D 8·9 的作品）在 Wine 中切换全屏后失去鼠标或键盘响应，通常是因为游戏调用了**独占全屏（Exclusive Fullscreen）与分辨率切换接口**，导致 Wine 的窗口驱动（如 macOS 的 `winemac.drv`）丢失输入焦点或卡死在渲染表面切换上。

针对此类作品，通过图形包装器拦截老旧的 DirectDraw / D3D8·9 调用，将其转为现代无边框全屏：

1. **DirectDraw 游戏：使用 `cnc-ddraw`**
   * 下载 `cnc-ddraw` 的 `ddraw.dll` 与 `ddraw.ini` 放入游戏主程序（`.exe`）同级目录。
   * 在 `winecfg` 的 **函数库（Libraries）** 中添加 `ddraw` 覆盖项，设为 **原装先于内建（Native, then Builtin）**。
   * 它会自动将独占全屏转为现代无边框窗口，并支持双线性及整数缩放。
2. **Direct3D 8/9 游戏：使用 `DxWrapper`**
   * Enhanced Compatibility Mode 可按静态导入提示授权安装适用的 x86 stub 与 DxWrapper 配置文件。



### 本地编译开发

准备好最新版 [Xcode](https://developer.apple.com/xcode/) 与对应版本的 macOS SDK。

1. 克隆仓库：
   ```bash
   git clone https://github.com/frienkie/Galvados.git
   cd Galvados
   ```
2. 使用 Xcode 打开工程文件：
   ```bash
   open Galvados.xcodeproj
   ```
3. 在 Xcode 中选择 `Galvados` Scheme，按 `Command + R` 编译并运行。

## 感谢

- **[Whisky (frankea/Whisky)](https://github.com/frankea/Whisky)** - 本项目的直接开发基础，提供 macOS 原生 Swift + Wine 架构与运行库支持

- **[WineHQ](https://www.winehq.org/)** - 为在类 Unix 系统上运行 Windows 应用提供核心兼容层支持

- **[DXMT](https://github.com/3Shain/dxmt)** / **[DXVK](https://github.com/doitsujin/dxvk)** - 提供开源 Direct3D 图形转换层支持

- **[Anime4K](https://github.com/bloc97/Anime4K)** / **[ACNetGLSL](https://github.com/TianZerL/ACNetGLSL)** - 提供开源二次元实时超分辨率着色器与权重支持

- **[VNDB](https://vndb.org/)** / **[Bangumi](https://bangumi.tv/)** - 视觉小说社区与元数据生态

特别感谢开源社区在 macOS 游戏兼容层与 CJK 字体渲染排查上做出的贡献！

## 许可证

本项目基于 [Whisky](https://github.com/frankea/Whisky) 开发，遵循 **[GNU General Public License v3.0 (GPL-3.0)](LICENSE)** 开源协议。

- 第三方开源组件（如 Wine、DXMT、DXVK 等）均遵循其各自的开源许可证（分别为 LGPL-2.1、MIT、zlib/libpng 等），其版权归原作者所有。
- 本项目**不包含也不分发**任何 Apple Game Porting Toolkit（GPTK / D3DMetal）专有文件；相关功能需由用户从 Apple 官方渠道自行获取并在本地导入使用。
- 本项目**不包含也不分发**任何游戏文件；相关功能需由用户从正版渠道自行购买和下载。

## Star 历史

<a href="https://www.star-history.com/?repos=frienkie%2FGalvados&type=date&legend=top-left">
 <picture>
   <source media="(prefers-color-scheme: dark)" srcset="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&theme=dark&legend=top-left" />
   <source media="(prefers-color-scheme: light)" srcset="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&legend=top-left" />
   <img alt="Star History Chart" src="https://api.star-history.com/chart?repos=frienkie/Galvados&type=date&legend=top-left" />
 </picture>
</a>
