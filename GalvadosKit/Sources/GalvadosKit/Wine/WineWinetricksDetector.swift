//
//  WineWinetricksDetector.swift
//  GalvadosKit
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

/// Winetricks 推荐置信度：高置信度对应缺失的运行库，低一档对应播片或可选兼容性组件
public enum WinetricksRecommendationConfidence: Int, Comparable, Sendable {
    case recommended = 0
    case optional = 1

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

/// 单条推荐执行的 Winetricks 指令及其命中依据
public struct WinetricksRecommendation: Identifiable, Hashable, Sendable {
    public var id: String { verb }

    public let verb: String
    public let confidence: WinetricksRecommendationConfidence
    public let matchedIndicators: [String]
    public let alreadyInstalled: Bool

    public init(
        verb: String,
        confidence: WinetricksRecommendationConfidence,
        matchedIndicators: [String],
        alreadyInstalled: Bool
    ) {
        self.verb = verb
        self.confidence = confidence
        self.matchedIndicators = matchedIndicators
        self.alreadyInstalled = alreadyInstalled
    }
}

/// 单次游戏目录静态依赖扫描结果
public struct WinetricksDetectionReport: Equatable, Sendable {
    public let scannedFilesCount: Int
    public let recommendations: [WinetricksRecommendation]

    public init(scannedFilesCount: Int, recommendations: [WinetricksRecommendation]) {
        self.scannedFilesCount = scannedFilesCount
        self.recommendations = recommendations
    }
}

/// 基于游戏 PE 静态导入表与目录特征检测所需 Winetricks 组件（只读扫描，不自动修改容器）
public enum WineWinetricksDetector {
    private static let maxSiblingDLLScanCount = 64
    private static let videoExtensions: Set<String> = ["wmv", "mpg", "mpeg", "avi", "mp4"]
    private static let mediaSubdirectoryNames: Set<String> = ["movie", "movies", "video", "videos", "data"]
    private static let directShowImportDLLs: Set<String> = ["quartz.dll", "amstream.dll", "devenum.dll"]
    private static let mediaFoundationDLLs: Set<String> = ["mfplat.dll", "mfreadwrite.dll"]
    private static let directMusicDLLs: Set<String> = ["dmusic.dll", "dmime.dll"]

    private static let exactRuntimeMap: [String: String] = [
        "msvcp120.dll": "vcrun2013",
        "msvcr120.dll": "vcrun2013",
        "msvcp110.dll": "vcrun2012",
        "msvcr110.dll": "vcrun2012",
        "msvcp100.dll": "vcrun2010",
        "msvcr100.dll": "vcrun2010",
        "msvcp90.dll": "vcrun2008",
        "msvcr90.dll": "vcrun2008",
        "msvcp80.dll": "vcrun2005",
        "msvcr80.dll": "vcrun2005",
        "mfc42.dll": "mfc42",
        "mfc42u.dll": "mfc42",
        "msvbvm60.dll": "vb6run",
        "d3dcompiler_47.dll": "d3dcompiler_47",
        "d3dcompiler_43.dll": "d3dcompiler_43"
    ]

    private static let canonicalOrder: [String] = [
        "vcrun2022", "vcrun2013", "vcrun2012", "vcrun2010", "vcrun2008", "vcrun2005",
        "mfc42", "vb6run",
        "d3dx9", "d3dx10", "d3dx11_43", "d3dcompiler_47", "d3dcompiler_43", "xinput",
        "dotnetdesktop6", "dotnet48",
        "quartz", "lavfilters", "mf", "directmusic", "xact"
    ]
    private static let orderIndex: [String: Int] = Dictionary(
        uniqueKeysWithValues: canonicalOrder.enumerated().map { ($1, $0) }
    )
    private static let directoryResourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isDirectoryKey, .isSymbolicLinkKey
    ]
    private static let subdirResourceKeys: Set<URLResourceKey> = [
        .isRegularFileKey, .isSymbolicLinkKey
    ]

    public static func inspect(executable: URL, bottleURL: URL) -> WinetricksDetectionReport {
        let directory = executable.deletingLastPathComponent()
        let directoryScan = scanDirectory(directory, executable: executable)
        let installedVerbs = loadInstalledVerbs(in: bottleURL)

        var importedDLLs = Set<String>()
        var scannedFilesCount = 0

        for targetURL in directoryScan.peTargets {
            guard let peFile = try? PEFile(url: targetURL),
                  let imports = try? peFile.staticImports() else {
                continue
            }
            scannedFilesCount += 1
            importedDLLs.formUnion(imports.dllNames)
        }

        // 游戏目录自带的原生 DLL 不再视为缺失运行库
        let missingImports = importedDLLs.subtracting(directoryScan.bundledDLLs)

        var matchedIndicatorsByVerb: [String: (confidence: WinetricksRecommendationConfidence, indicators: Set<String>)] = [:]
        func record(_ verb: String, confidence: WinetricksRecommendationConfidence, indicator: String) {
            var entry = matchedIndicatorsByVerb[verb] ?? (confidence, [])
            if confidence < entry.confidence {
                entry.confidence = confidence
            }
            entry.indicators.insert(indicator)
            matchedIndicatorsByVerb[verb] = entry
        }

        for dll in missingImports {
            if dll.hasPrefix("msvcp140") || dll.hasPrefix("vcruntime140") {
                record("vcrun2022", confidence: .recommended, indicator: dll)
            } else if let mapped = exactRuntimeMap[dll] {
                record(mapped, confidence: .recommended, indicator: dll)
            } else if dll.hasPrefix("d3dx9_"), dll.hasSuffix(".dll") {
                record("d3dx9", confidence: .recommended, indicator: dll)
            } else if dll.hasPrefix("d3dx10_"), dll.hasSuffix(".dll") {
                record("d3dx10", confidence: .recommended, indicator: dll)
            } else if dll.hasPrefix("d3dx11_"), dll.hasSuffix(".dll") {
                record("d3dx11_43", confidence: .recommended, indicator: dll)
            } else if dll.hasPrefix("xinput1_"), dll.hasSuffix(".dll") {
                record("xinput", confidence: .recommended, indicator: dll)
            } else if mediaFoundationDLLs.contains(dll) {
                record("mf", confidence: .optional, indicator: dll)
            } else if directMusicDLLs.contains(dll) {
                record("directmusic", confidence: .optional, indicator: dll)
            } else if dll.hasPrefix("xactengine"), dll.hasSuffix(".dll") {
                record("xact", confidence: .optional, indicator: dll)
            }
        }

        // .NET Core/.NET 6+ 桌面运行时优先级高于传统 .NET Framework 4.8
        if let runtimeConfigName = directoryScan.dotnetRuntimeConfigName {
            record("dotnetdesktop6", confidence: .recommended, indicator: runtimeConfigName)
        } else if missingImports.contains("mscoree.dll") {
            record("dotnet48", confidence: .recommended, indicator: "mscoree.dll")
        }

        // DirectShow 播片依赖既看导入表也看目录常见视频资源（二者命其一即可给可选建议）
        var mediaIndicators = importedDLLs.intersection(directShowImportDLLs)
        mediaIndicators.formUnion(directoryScan.mediaIndicators)
        for indicator in mediaIndicators {
            record("quartz", confidence: .optional, indicator: indicator)
            record("lavfilters", confidence: .optional, indicator: indicator)
        }

        let recommendations = matchedIndicatorsByVerb.map { verb, entry in
            WinetricksRecommendation(
                verb: verb,
                confidence: entry.confidence,
                matchedIndicators: entry.indicators.sorted(),
                alreadyInstalled: installedVerbs.contains(verb.lowercased())
            )
        }.sorted { lhs, rhs in
            if lhs.confidence != rhs.confidence {
                return lhs.confidence < rhs.confidence
            }
            if lhs.alreadyInstalled != rhs.alreadyInstalled {
                return !lhs.alreadyInstalled && rhs.alreadyInstalled
            }
            let lhsRank = orderIndex[lhs.verb] ?? Int.max
            let rhsRank = orderIndex[rhs.verb] ?? Int.max
            if lhsRank != rhsRank {
                return lhsRank < rhsRank
            }
            return lhs.verb < rhs.verb
        }

        return WinetricksDetectionReport(
            scannedFilesCount: scannedFilesCount,
            recommendations: recommendations
        )
    }

    private struct DirectoryScanResult {
        var peTargets: [URL]
        var bundledDLLs: Set<String>
        var dotnetRuntimeConfigName: String?
        var mediaIndicators: Set<String>
    }

    private static func scanDirectory(_ directory: URL, executable: URL) -> DirectoryScanResult {
        let fileManager = FileManager.default
        let standardizedExecutable = executable.standardizedFileURL
        let entries = (try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: Array(directoryResourceKeys),
            options: [.skipsHiddenFiles]
        )) ?? []

        var peTargets: [URL] = []
        if isRegularNonSymlinkFile(executable) {
            peTargets.append(executable)
        }

        var siblingDLLs: [URL] = []
        var bundledDLLs = Set<String>()
        var dotnetRuntimeConfigName: String?
        var mediaIndicators = Set<String>()
        var subdirsToCheck: [URL] = []

        let sortedEntries = entries.sorted { $0.lastPathComponent < $1.lastPathComponent }
        for entry in sortedEntries {
            guard let values = try? entry.resourceValues(forKeys: directoryResourceKeys),
                  values.isSymbolicLink != true else {
                continue
            }
            let lowerName = entry.lastPathComponent.lowercased()
            if values.isDirectory == true {
                if mediaSubdirectoryNames.contains(lowerName) {
                    subdirsToCheck.append(entry)
                }
                continue
            }
            guard values.isRegularFile == true else { continue }

            let ext = entry.pathExtension.lowercased()
            if ext == "dll" {
                bundledDLLs.insert(lowerName)
                if entry.standardizedFileURL != standardizedExecutable {
                    siblingDLLs.append(entry)
                }
            } else if dotnetRuntimeConfigName == nil, lowerName.hasSuffix(".runtimeconfig.json") {
                dotnetRuntimeConfigName = entry.lastPathComponent
            } else if videoExtensions.contains(ext) {
                mediaIndicators.insert("*.\(ext)")
            }
        }

        for subdir in subdirsToCheck {
            let subEntries = (try? fileManager.contentsOfDirectory(
                at: subdir,
                includingPropertiesForKeys: Array(subdirResourceKeys),
                options: [.skipsHiddenFiles]
            )) ?? []
            for subEntry in subEntries {
                guard let values = try? subEntry.resourceValues(forKeys: subdirResourceKeys),
                      values.isSymbolicLink != true,
                      values.isRegularFile == true else {
                    continue
                }
                let ext = subEntry.pathExtension.lowercased()
                if videoExtensions.contains(ext) {
                    mediaIndicators.insert("\(subdir.lastPathComponent)/*.\(ext)")
                }
            }
        }

        peTargets.append(contentsOf: siblingDLLs.prefix(maxSiblingDLLScanCount))
        return DirectoryScanResult(
            peTargets: peTargets,
            bundledDLLs: bundledDLLs,
            dotnetRuntimeConfigName: dotnetRuntimeConfigName,
            mediaIndicators: mediaIndicators
        )
    }

    private static func isRegularNonSymlinkFile(_ url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]) else {
            return false
        }
        return values.isSymbolicLink != true && values.isRegularFile == true
    }

    private static func loadInstalledVerbs(in bottleURL: URL) -> Set<String> {
        let logURL = bottleURL.appending(path: "winetricks.log")
        guard let content = try? String(contentsOf: logURL, encoding: .utf8) else {
            return []
        }
        var installed = Set<String>()
        for line in content.split(whereSeparator: \.isNewline) {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !trimmed.hasPrefix("#") else { continue }
            if let verb = trimmed.split(whereSeparator: \.isWhitespace).first {
                installed.insert(String(verb).lowercased())
            }
        }
        return installed
    }
}
