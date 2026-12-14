//
//  Winetricks.swift
//  Whisky
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import Foundation
import AppKit
import os
import GalvadosKit

enum WinetricksInstallError: LocalizedError, Sendable {
    case invalidResponse
    case checksumMismatch

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return String(localized: "winetricks.error.invalidResponse")
        case .checksumMismatch:
            return String(localized: "winetricks.error.checksumMismatch")
        }
    }
}

enum WinetricksCategories: String, Sendable {
    case apps
    case benchmarks
    case dlls
    case fonts
    case games
    case settings
}

struct WinetricksVerb: Identifiable, Hashable, Sendable {
    var id = UUID()

    var name: String
    var description: String
}

struct WinetricksCategory: Sendable {
    var category: WinetricksCategories
    var verbs: [WinetricksVerb]
}

class Winetricks {
    private static let pinnedScriptURLString =
        "https://raw.githubusercontent.com/Winetricks/winetricks/20260125/src/winetricks"
    private static let pinnedByteCount = 830_687
    private static let pinnedSHA256 =
        "431f82fc74000e6c864409f1d8fb495d696c03928808e3e8acffc45179312a7b"

    static let winetricksURL: URL = WhiskyWineInstaller.libraryFolder
        .appending(path: "winetricks")

    /// 运行时缺失 `verbs.txt` 时提供的精选高频指令兜底清单
    static let builtinCategories: [WinetricksCategory] = [
        WinetricksCategory(
            category: .dlls,
            verbs: [
                // 视觉小说与老游戏高频音视频解码组件
                WinetricksVerb(name: "quartz", description: "DirectShow core runtime (fixes black/frozen OP/ED cutscenes)"),
                WinetricksVerb(name: "lavfilters", description: "Open-source DirectShow audio/video decoders (WMV, H.264, MPEG)"),
                WinetricksVerb(name: "amstream", description: "DirectShow multimedia stream support for legacy engines"),
                WinetricksVerb(name: "devenum", description: "DirectShow filter device enumerator"),
                WinetricksVerb(name: "mf", description: "Microsoft Media Foundation codecs"),
                WinetricksVerb(name: "wmp11", description: "Windows Media Player 11 codecs (WMV/WMA playback)"),
                WinetricksVerb(name: "directmusic", description: "DirectMusic MIDI/BGM audio playback components"),
                WinetricksVerb(name: "xact", description: "Microsoft XACT / XAudio audio runtime"),
                // Visual C++ 与 .NET 运行库
                WinetricksVerb(name: "vcrun2022", description: "Visual C++ 2015-2022 Redistributable (msvcp140 / vcruntime140)"),
                WinetricksVerb(name: "vcrun2013", description: "Visual C++ 2013 Redistributable (msvcp120 / msvcr120)"),
                WinetricksVerb(name: "vcrun2012", description: "Visual C++ 2012 Redistributable (msvcp110 / msvcr110)"),
                WinetricksVerb(name: "vcrun2010", description: "Visual C++ 2010 Redistributable (msvcp100 / msvcr100)"),
                WinetricksVerb(name: "vcrun2008", description: "Visual C++ 2008 Redistributable (msvcp90 / msvcr90)"),
                WinetricksVerb(name: "vcrun2005", description: "Visual C++ 2005 Redistributable (msvcp80 / msvcr80)"),
                WinetricksVerb(name: "mfc42", description: "Visual C++ 6.0 / MFC 4.2 legacy libraries"),
                WinetricksVerb(name: "vb6run", description: "Visual Basic 6.0 runtime (msvbvm60)"),
                WinetricksVerb(name: "dotnet48", description: ".NET Framework 4.8 Desktop Runtime"),
                WinetricksVerb(name: "dotnetdesktop6", description: ".NET 6 Desktop Runtime"),
                WinetricksVerb(name: "gdiplus", description: "Microsoft GDI+ graphics library"),
                // DirectX 与输入扩展
                WinetricksVerb(name: "d3dx9", description: "Direct3D 9 extensions (d3dx9_24..43)"),
                WinetricksVerb(name: "d3dx10", description: "Direct3D 10 extensions"),
                WinetricksVerb(name: "d3dx11_43", description: "Direct3D 11 extensions (d3dx11_43)"),
                WinetricksVerb(name: "d3dcompiler_47", description: "HLSL shader compiler 47"),
                WinetricksVerb(name: "d3dcompiler_43", description: "HLSL shader compiler 43"),
                WinetricksVerb(name: "dinput8", description: "DirectInput 8 controller/input library"),
                WinetricksVerb(name: "xinput", description: "Xbox XInput gamepad library"),
                WinetricksVerb(name: "physx", description: "NVIDIA PhysX runtime")
            ]
        ),
        WinetricksCategory(
            category: .fonts,
            verbs: [
                WinetricksVerb(name: "cjkfonts", description: "All Chinese, Japanese, and Korean fallback fonts"),
                WinetricksVerb(name: "fakejapanese", description: "Substitute MS Gothic / Mincho for Japanese titles"),
                WinetricksVerb(name: "fakechinese", description: "Substitute SimSun for Chinese titles"),
                WinetricksVerb(name: "meiryo", description: "Japanese Meiryo UI font"),
                WinetricksVerb(name: "corefonts", description: "MS Arial, Courier, and Times New Roman fonts"),
                WinetricksVerb(name: "tahoma", description: "MS Tahoma UI font")
            ]
        ),
        WinetricksCategory(
            category: .settings,
            verbs: [
                WinetricksVerb(name: "nocrashdialog", description: "Disable Wine crash dialog popups on exit"),
                WinetricksVerb(name: "fontsmooth=rgb", description: "Enable RGB subpixel font smoothing"),
                WinetricksVerb(name: "videomemorysize=4096", description: "Report 4096 MB VRAM to Direct3D applications"),
                WinetricksVerb(name: "videomemorysize=2048", description: "Report 2048 MB VRAM to legacy applications"),
                WinetricksVerb(name: "win10", description: "Set bottle Windows version to Windows 10"),
                WinetricksVerb(name: "win7", description: "Set bottle Windows version to Windows 7"),
                WinetricksVerb(name: "winxp", description: "Set bottle Windows version to Windows XP"),
                WinetricksVerb(name: "sandbox", description: "Isolate bottle user directories from macOS home folder")
            ]
        )
    ]

    private static let builtinDescriptionByVerb: [String: String] = Dictionary(
        builtinCategories.flatMap(\.verbs).map { ($0.name.lowercased(), $0.description) },
        uniquingKeysWith: { first, _ in first }
    )

    static func description(for verb: String) -> String? {
        builtinDescriptionByVerb[verb.lowercased()]
    }

    /// 依次在运行时目录、应用包资源及 Homebrew 路径查找可用的 winetricks 脚本
    static func resolveExecutableURL() -> URL? {
        let fileManager = FileManager.default
        var candidates: [URL] = [winetricksURL]
        if let bundled = Bundle.main.url(forResource: "winetricks", withExtension: nil) {
            candidates.append(bundled)
        }
        candidates.append(URL(filePath: "/opt/homebrew/bin/winetricks"))
        candidates.append(URL(filePath: "/usr/local/bin/winetricks"))
        return candidates.first { fileManager.isExecutableFile(atPath: $0.path(percentEncoded: false)) }
    }

    /// 若系统与运行时均未安装 winetricks，则自动下载并校验安装官方固定版本
    @discardableResult
    static func ensureInstalled() async throws -> URL {
        if let existing = resolveExecutableURL() {
            return existing
        }
        return try await installScript(to: winetricksURL)
    }

    @discardableResult
    static func installScript(to destination: URL = winetricksURL) async throws -> URL {
        guard let url = URL(string: pinnedScriptURLString), url.scheme == "https" else {
            throw WinetricksInstallError.invalidResponse
        }
        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse,
              http.statusCode == 200,
              http.url?.scheme == "https" else {
            throw WinetricksInstallError.invalidResponse
        }

        // 核对字节长度、脚本头与 SHA-256，防止网络劫持或不完整下载写入运行时目录
        let sha256 = data.sha256Hex
        guard data.count == pinnedByteCount,
              sha256 == pinnedSHA256,
              let header = String(data: data.prefix(64), encoding: .utf8),
              header.hasPrefix("#!/bin/sh") else {
            throw WinetricksInstallError.checksumMismatch
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try data.write(to: destination, options: .atomic)
        try fileManager.setAttributes([.posixPermissions: 0o755], ofItemAtPath: destination.path(percentEncoded: false))
        return destination
    }

    /// 根据容器的同步模式生成与后台 wineserver 一致的环境变量，避免 MSYNC/ESYNC 不匹配导致执行失败
    private static func syncEnvironmentAssignments(for bottle: Bottle) -> [String] {
        var assignments = ["WINEFSYNC=0"]
        switch bottle.settings.enhancedSync {
        case .msync:
            assignments.append("WINEMSYNC=1")
            assignments.append("WINEESYNC=1")
        case .esync:
            assignments.append("WINEESYNC=1")
        case .none:
            break
        }
        return assignments
    }

    /// 包装 Winetricks 执行命令：仅在退出码为 0 时关闭对应终端标签/窗口，并在无剩余窗口时完全退出 Terminal.app
    private static func wrapCommandWithAutoQuitOnSuccess(_ command: String) -> String {
        let appleScriptLines = [
            "on run argv",
            "set targetTTY to item 1 of argv",
            "tell application \"Terminal\"",
            "repeat with w in (every window)",
            "try",
            "set matchedTabs to (every tab of w whose tty is targetTTY)",
            "if (count of matchedTabs) > 0 then",
            "if (count of tabs of w) is 1 then",
            "close w saving no",
            "else",
            "close matchedTabs",
            "end if",
            "end if",
            "end try",
            "end repeat",
            "if (count of windows) is 0 then quit",
            "end tell",
            "end run"
        ]
        let osascriptArgs = appleScriptLines
            .map { "-e \($0.shellSingleQuoted)" }
            .joined(separator: " ")
        let watcherScript = "sleep 0.4; /usr/bin/osascript \(osascriptArgs) \"$1\""
        let quotedWatcher = watcherScript.shellSingleQuoted
        return "\(command); _wt_status=$?; "
            + "if [ $_wt_status -eq 0 ]; then "
            + "_wt_tty=$(tty 2>/dev/null); "
            + "if [ -n \"$_wt_tty\" ]; then "
            + "nohup /bin/sh -c \(quotedWatcher) _ \"$_wt_tty\" </dev/null >/dev/null 2>&1 & "
            + "fi; exit 0; fi"
    }

    static func runCommand(verbs: [String], bottle: Bottle) async {
        let sanitized = verbs
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !sanitized.isEmpty else { return }

        let executableURL: URL
        do {
            executableURL = try await ensureInstalled()
        } catch {
            await MainActor.run {
                let alert = NSAlert()
                alert.messageText = String(localized: "winetricks.error.installFailed")
                alert.informativeText = error.localizedDescription
                alert.alertStyle = .critical
                alert.addButton(withTitle: String(localized: "button.ok"))
                alert.runModal()
            }
            return
        }

        var pathSegments = [WhiskyWineInstaller.binFolder.path(percentEncoded: false)]
        if let cabextractDir = Bundle.main.url(forResource: "cabextract", withExtension: nil)?
            .deletingLastPathComponent().path(percentEncoded: false) {
            pathSegments.append(cabextractDir)
        }
        pathSegments.append("/opt/homebrew/bin")
        pathSegments.append("/usr/local/bin")
        let quotedPathPrefix = pathSegments.map(\.shellSingleQuoted).joined(separator: ":")
        let prefixPath = bottle.url.path(percentEncoded: false).shellSingleQuoted
        let scriptPath = executableURL.path(percentEncoded: false).shellSingleQuoted
        let quotedArgs = sanitized.map(\.shellSingleQuoted).joined(separator: " ")
        let syncEnv = syncEnvironmentAssignments(for: bottle).joined(separator: " ")
        let rawCommand = "PATH=\(quotedPathPrefix):\"$PATH\" "
            + "WINE=wine64 WINESERVER=wineserver \(syncEnv) "
            + "WINEPREFIX=\(prefixPath) \(scriptPath) \(quotedArgs)"
        let winetricksCmd = wrapCommandWithAutoQuitOnSuccess(rawCommand)

        let script = winetricksCmd.terminalAppleScript

        var error: NSDictionary?
        if let appleScript = NSAppleScript(source: script) {
            appleScript.executeAndReturnError(&error)

            if let error = error {
                print(error)
                if let description = error["NSAppleScriptErrorMessage"] as? String {
                    await MainActor.run {
                        let alert = NSAlert()
                        alert.messageText = String(localized: "alert.message")
                        alert.informativeText = String(localized: "alert.info")
                            + " \(sanitized.joined(separator: " ")): "
                            + description
                        alert.alertStyle = .critical
                        alert.addButton(withTitle: String(localized: "button.ok"))
                        alert.runModal()
                    }
                }
            }
        }
    }

    private struct VerbsCacheState: Sendable {
        var modificationDate: Date?
        var categories: [WinetricksCategory]?
    }

    private static let verbsCache = OSAllocatedUnfairLock(initialState: VerbsCacheState())

    static func parseVerbs() async -> [WinetricksCategory] {
        // Read the local verbs file directly from disk instead of URLSession.
        let verbsURL = WhiskyWineInstaller.libraryFolder.appending(path: "verbs.txt")
        let verbsPath = verbsURL.path(percentEncoded: false)
        let mtime = (try? FileManager.default.attributesOfItem(atPath: verbsPath))?[.modificationDate] as? Date
        if let mtime,
           let cached = verbsCache.withLock({ state -> [WinetricksCategory]? in
               guard state.modificationDate == mtime else { return nil }
               return state.categories
           }) {
            return cached
        }

        guard let verbs = try? String(contentsOf: verbsURL, encoding: .utf8) else {
            return builtinCategories
        }

        // Read the file line by line
        let lines = verbs.components(separatedBy: .newlines)
        var categories: [WinetricksCategory] = []
        var currentCategory: WinetricksCategory?

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty {
                continue
            }

            // Categories are labeled as "===== <name> ====="
            if line.starts(with: "=====") {
                // If we have a current category, add it to the list
                if let currentCategory = currentCategory {
                    categories.append(currentCategory)
                }

                // Create a new category
                let categoryName = line.replacingOccurrences(of: "=====", with: "").trimmingCharacters(in: .whitespaces)
                if let cateogry = WinetricksCategories(rawValue: categoryName) {
                    currentCategory = WinetricksCategory(category: cateogry,
                                                         verbs: [])
                } else {
                    currentCategory = nil
                }
            } else {
                guard currentCategory != nil else {
                    continue
                }

                // If we have a current category, add the verb to it
                // Verbs eg. "3m_library               3M Cloud Library (3M Company, 2015) [downloadable]"
                let verbName: String
                let verbDescription: String
                if let spaceIndex = line.firstIndex(where: \.isWhitespace) {
                    verbName = String(line[..<spaceIndex])
                    verbDescription = String(line[spaceIndex...]).trimmingCharacters(in: .whitespaces)
                } else {
                    verbName = line
                    verbDescription = ""
                }
                currentCategory?.verbs.append(WinetricksVerb(name: verbName, description: verbDescription))
            }
        }

        // Add the last category
        if let currentCategory = currentCategory {
            categories.append(currentCategory)
        }

        let resolved = categories.isEmpty ? builtinCategories : categories
        if let mtime {
            verbsCache.withLock { state in
                state.modificationDate = mtime
                state.categories = resolved
            }
        }
        return resolved
    }
}
