# AGENTS.md

## 项目目标

Galvados 是面向 macOS 的原生 Galgame / 视觉小说游戏库与 Wine 运行管理工具，基于 Whisky 演进。修改应优先保持 macOS 原生体验，并注意游戏启动、Wine 容器、存档和 CJK 字体兼容性。

## 开始修改前

- 先阅读相关实现及调用方，确认行为和数据流；不要只根据文件名或旧注释推断。
- 本仓库包含从 Whisky 沿用的文件名、注释和标识。除非任务需要，不要做无关的整体重命名或清理；新增、面向用户的内容使用 Galvados 的名称。
- 如果目录中有更近层级的 `AGENTS.md`，一并遵守。保持改动聚焦，不覆盖用户已有的修改或本地数据。

## Skills 使用规则

- 开始编码前，检查 `.agents/skills/` 中与当前任务相关的技能，并阅读其 `SKILL.md`；不要只凭技能名称推断步骤。
- 按每个技能 frontmatter 中的 `description` 触发。涉及 Wine 瓶/存档/运行库配置时使用 `wine-bottle-data-safety`；涉及 GPTK / D3DMetal 导入、验证、部署或移除时使用 `gptk-payload-lifecycle`；涉及 SwiftUI / AppKit 界面、本地化或无障碍时使用 `swiftui-localization`。
- 一个任务同时符合多个技能时，全部阅读并遵循；技能只补充本文件，不覆盖本文件的项目约束，也不授予破坏性操作或外部发布的权限。
- 修改技能或新增相关功能时，同步维护技能的触发描述与操作步骤，避免规则和实际实现脱节。

## 项目结构

- `Galvados/`：SwiftUI macOS 应用、视图、视图模型、资源与本地化。
- `GalvadosKit/Sources/GalvadosKit/`：Swift Package，共享模型、Wine / GPTK 管理、容器配置、可执行文件解析及 CJK 字体处理。
- `GalvadosCmd/`：命令行工具。
- `GalvadosThumbnail/`：Finder Quick Look 缩略图扩展。
- `Galvados.xcodeproj`：Xcode 工程；当前 scheme 包括 `Galvados`、`GalvadosCmd`、`GalvadosKit` 和 `GalvadosThumbnail`。

## 技术与代码约定

- 使用 Swift、SwiftUI、AppKit 和 Swift Package Manager；保持与现有代码及 Swift 6 并发检查兼容。
- 项目最低部署版本为 macOS 26.0（Package.swift 与 Xcode 工程均有配置）。不要在未确认兼容性的情况下引入更高版本 API 或新的依赖。
- 遵循现有 Swift 风格：4 个空格缩进、清晰的小范围改动；不要为了消除警告随意关闭 SwiftLint 规则。仓库配置见 `.swiftlint.yml`。
- 优先复用现有类型、扩展和错误处理方式。涉及并发时，保持隔离边界明确，避免不必要的共享可变状态。
- 涉及 Wine 容器、字体链接、注册表、运行库安装或升级时，仔细确认路径与幂等性；不得为了测试或实现方便删除、重建或覆盖用户容器、游戏目录、存档或运行库。
- 涉及游戏运行问题，如果是后端问题的话，不要只修复一个后端，其他后端也需要检查是否可以修复。
- UI修改之外的验证交给用户来完成，完成修改后直接停止。只有UI的变动需要完成编译确认。

## 用户可见内容与本地化

- UI 文案使用本地化键，不要把新文案硬编码在 SwiftUI 视图中。
- 本地化资源是 `Galvados/Localizable.xcstrings`，其源语言为英文。添加或修改文案时遵循相邻条目的键名、占位符及 plural 形式；保留已有翻译，不要批量改写无关条目。
- 调整 UI 时沿用现有 SwiftUI / AppKit 模式，并检查窗口尺寸、可访问性标签及长文本表现。

## 构建与验证

在 macOS 上使用项目自带的 Xcode 工程。构建主应用：

```bash
xcodebuild -project Galvados.xcodeproj -scheme Galvados -configuration Debug -destination 'platform=macOS' build
```

构建共享包：

```bash
swift build --package-path GalvadosKit
```

- 修改后优先运行与改动匹配的构建或测试；检查 `xcodebuild -list -project Galvados.xcodeproj` 和 package manifest，确认可用 scheme / test target，不要假设仓库已有某个测试套件。
- 本地环境缺少 Xcode、签名或外部运行库时，说明未能验证的部分及原因，不要声称构建或运行成功。
- 修改 UI 时，如条件允许，在 Xcode 中运行并检查实际界面；提交 UI 变更时附截图。
