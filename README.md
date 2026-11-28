<div align="center">
  <div style="width:200px">
    <img src="images/image.jpeg" alt="Galvados" width="180">
  </div>

<h1>Galvados</h1>

![Status](https://img.shields.io/badge/status-active-brightgreen) ![Platform](https://img.shields.io/badge/platform-macOS-orange) ![Release](https://img.shields.io/github/v/release/frienkie/Galvados) ![Downloads](https://img.shields.io/github/downloads/frienkie/Galvados/total) ![License](https://img.shields.io/github/license/frienkie/Galvados)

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
- 📦 **内置 Wine 运行库** - 集成预配置的 Wine 运行库，无需手动折腾底层依赖，首次启动即可快速完成环境初始化
- 🚀 **支持外部导入 GPTK** - 支持从外部导入 Apple Game Porting Toolkit（GPTK），解锁 D3DMetal 图形后端并扩展引擎兼容能力
- ⚙️ **4 种 Direct3D 图形后端切换** - 支持在 `D3DMetal`、`DXMT`、`DXVK` 与 `WineD3D` 之间按需切换，兼顾现代 3D 引擎性能与老旧 2D 引擎兼容性
- 🔍 **智能程序识别** - 自动扫描并智能识别游戏目录中的主执行程序，减少手动排查启动项与配置路径的繁琐操作
- 🔤 **CJK 字体度量自动校准** - 内置 `WineCJKFontNormalizer`，首次初始化自动生成符合 Windows 排版标准（`tmInternalLeading == 0`）的 `WhiskySansCJK.ttc` 与 `WhiskyPanCJK.ttf`，赋予独立 `nameID=1` 避免被系统字体覆盖，彻底修复文字底部笔画裁切问题
- 🔄 **无感容器升级与刷新** - 通过 `WineBottleProvisioning`（v4）在启动游戏时自动刷新字体软链接与注册表映射，无需删除重建容器即可保留原有存档与配置
- 📚 **原生 macOS 游戏库管理** - 基于 SwiftUI 构建，轻量流畅，支持集中收纳与快速启动本地视觉小说作品
- 🌏 **中日文运行环境适配** - 便捷管理容器区域设置（Locale）与字体映射，减少老引擎乱码与字体回退问题
- 🎨 **个性化封面与信息展示** - 支持管理游戏图标、封面与启动参数，打造整洁的桌面端视觉小说书架
- 💾 **独立容器与存档安全** - 清晰管理各容器路径与游戏目录，方便快速定位与备份存档

### 图形后端对照（运行模式）

| 图形后端 | 转换路径 | 主要支持版本 | 特点与适用场景 |
| :--- | :--- | :--- | :--- |
| **D3DMetal** | Direct3D → Metal | DX11 / DX12 | Apple GPTK 官方转换层（需外部导入 GPTK）；适合高负载 3D、Unreal 或新一代 DX11/12 引擎作品 |
| **DXMT** | Direct3D → Metal | DX10 / DX11 | 开源 Metal 原生转换层，绕过 Vulkan 额外开销，轻量高效；适合 Unity 及现代 DX11 视觉小说引擎 |
| **DXVK** | Direct3D → Vulkan (MoltenVK) | DX8 / DX9 / DX10 / DX11 | 生态成熟、兼容性均衡；适合绝大多数中后期 DX9～DX11 经典引擎作品 |
| **WineD3D** | Direct3D → OpenGL / Vulkan | DirectDraw / DX1～DX11 | Wine 原生内置后端，对旧版接口支持最全；适合早期 2D 老引擎或在其余后端出现黑屏、花屏时作为兜底方案 |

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

### 本地运行

准备好最新版 [Xcode](https://developer.apple.com/xcode/) 与对应版本的 macOS SDK。

1. 克隆仓库：
   ```bash
   git clone [https://github.com/frienkie/Galvados.git](https://github.com/frienkie/Galvados.git)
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
