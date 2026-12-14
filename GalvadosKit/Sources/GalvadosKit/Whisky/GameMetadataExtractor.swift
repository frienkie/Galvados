//
//  GameMetadataExtractor.swift
//  WhiskyKit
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

import CoreGraphics
import Foundation
import ImageIO
import NaturalLanguage

/// 从本地可执行文件提取出的多维搜索线索与标识
public struct ExtractedGameQuery: Sendable {
    public let queries: [String]
    public let steamAppId: String?
    public let dlsiteId: String?
    public let fallbackName: String

    public var searchQuery: String {
        queries.first ?? fallbackName
    }
}

/// 负责从路径/PE 资源提取多维线索、深度清洗名称、计算模糊相似度与缓存封面
public enum GameMetadataExtractor {
    private static let rootStopDirectories: Set<String> = [
        "drive_c", "program files", "program files (x86)", "users", "crossover",
        "desktop", "downloads", "documents", "games", "steamapps", "common",
        "volumes", "system32", "syswow64", "windows", "appdata", "roaming", "/"
    ]

    private static let techSubdirectories: Set<String> = [
        "bin", "binaries", "win64", "win32", "x64", "x86", "release", "shipping",
        "game", "data", "engine", "mono", "build", "dist",
        "standalonewindows64", "standalonewindows", "windowsnoeditor"
    ]

    private static let genericExecutableNames: Set<String> = [
        "game", "start", "play", "launch", "launcher", "main", "app", "client",
        "autorun", "run", "loader", "siglusengine", "bgi", "krkr", "nw", "setup", "install"
    ]

    private static let genericEngineKeywords: [String] = [
        "unity", "unreal", "bootstrappackagedgame", "tyranobuilder", "kirikiri",
        "siglusengine", "rpg maker", "rpgmaker", "nw.js", "electron", "application",
        "todo", "installer", "setup", "microsoft", "windows", "crashhandler", "updater"
    ]

    /// 综合目录层级、PE 内嵌版本信息、文件名与 steam_appid.txt 提取搜索线索
    public static func extractQuery(from fileURL: URL) -> ExtractedGameQuery {
        let pathString = fileURL.path(percentEncoded: false)
        let dlsiteId = detectDlsiteId(in: pathString)
        let steamAppId = findSteamAppId(near: fileURL)
        let fileBaseName = fileURL.deletingPathExtension().lastPathComponent
        let cleanFile = cleanGameTitle(fileBaseName)

        var rawCandidates: [String] = []
        rawCandidates.append(contentsOf: extractDirectoryCandidates(from: fileURL))
        rawCandidates.append(contentsOf: extractPEVersionCandidates(from: fileURL))

        var queries: [String] = []
        var seen = Set<String>()
        let appendUnique: (String) -> Void = { value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard trimmed.count >= 2 else { return }
            let key = normalizeForMatch(trimmed)
            guard !key.isEmpty, seen.insert(key).inserted else { return }
            queries.append(trimmed)
        }

        for candidate in rawCandidates {
            let cleaned = cleanGameTitle(candidate)
            appendUnique(cleaned)
            if let core = extractCoreSubtitleHead(from: cleaned) {
                appendUnique(core)
            }
        }
        // cleanFile 已在上文完成 cleanGameTitle 清洗，此处直接追加避免重复正则匹配
        if !genericExecutableNames.contains(cleanFile.lowercased()) {
            appendUnique(cleanFile)
            if let core = extractCoreSubtitleHead(from: cleanFile) {
                appendUnique(core)
            }
        }
        if let dlsiteId, queries.isEmpty { appendUnique(dlsiteId) }

        let finalQueries = Array(queries.prefix(4))
        let fallback = finalQueries.first ?? (cleanFile.isEmpty ? fileBaseName : cleanFile)
        return ExtractedGameQuery(
            queries: finalQueries.isEmpty ? [fallback] : finalQueries,
            steamAppId: steamAppId,
            dlsiteId: dlsiteId,
            fallbackName: fallback
        )
    }

    /// 深度清洗游戏标题中的括号标签、版本号、连写驼峰及发行/压制组后缀
    public static func cleanGameTitle(_ rawName: String) -> String {
        var text = stripBracketedSegments(rawName)
        text = replace(text, using: versionTokenRegex, with: " ")
        text = replace(text, using: dottedNumberRegex, with: " ")
        text = text.replacingOccurrences(of: "_", with: " ")
            .replacingOccurrences(of: ".", with: " ")
            .replacingOccurrences(of: "+", with: " ")
        text = splitCamelCase(text)
        text = stripTrailingNoiseTokens(text)

        let collapsed = text
            .components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: " -–—_:："))
        return collapsed.isEmpty ? rawName.trimmingCharacters(in: .whitespacesAndNewlines) : collapsed
    }

    /// 计算两个标题之间的模糊相似度（0.0 ~ 1.0）
    public static func fuzzySimilarity(_ lhs: String, _ rhs: String) -> Double {
        let normA = normalizeForMatch(lhs)
        let normB = normalizeForMatch(rhs)
        guard !normA.isEmpty, !normB.isEmpty else { return 0.0 }
        if normA == normB { return 1.0 }

        let (shortStr, longStr) = normA.count <= normB.count ? (normA, normB) : (normB, normA)
        let lengthRatio = Double(shortStr.count) / Double(longStr.count)
        if shortStr.count >= 2 && longStr.hasPrefix(shortStr) {
            return 0.86 + 0.12 * lengthRatio
        }
        if shortStr.count >= 2 && longStr.contains(shortStr) {
            return 0.72 + 0.16 * lengthRatio
        }

        let dice = bigramDiceSimilarity(normA, normB)
        let tokenScore = tokenOverlapSimilarity(lhs, rhs)
        return max(dice, tokenScore)
    }

    /// 游戏库内模糊搜索匹配
    public static func matchesLibrarySearch(entry: PinnedEntry, query: String) -> Bool {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        let meta = entry.pin.metadata
        var seen = Set<String>()
        let uniqueTitles = [
            entry.pin.name, meta?.localizedName, meta?.originalName, meta?.chineseName
        ].compactMap { $0 }.filter { seen.insert($0).inserted }

        if uniqueTitles.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) }) {
            return true
        }
        if let dev = meta?.developer, dev.localizedCaseInsensitiveContains(trimmed) {
            return true
        }
        if meta?.tags.contains(where: { $0.localizedCaseInsensitiveContains(trimmed) }) == true {
            return true
        }
        let normQuery = normalizeForMatch(trimmed)
        let queryBigrams = normQuery.isEmpty ? [] : characterBigrams(normQuery)
        let queryTokens = normalizedTokens(trimmed)
        return uniqueTitles.contains { title in
            fuzzySimilarity(
                title: title,
                rawQuery: trimmed,
                normalizedQuery: normQuery,
                queryBigrams: queryBigrams,
                queryTokens: queryTokens
            ) >= 0.48
        }
    }

    /// 识别路径或名称中的 DLsite 作品号
    public static func detectDlsiteId(in text: String) -> String? {
        guard let regex = dlsiteIdRegex else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, range: range),
              let swiftRange = Range(match.range, in: text) else {
            return nil
        }
        return String(text[swiftRange]).uppercased()
    }

    /// 清理简介中的 BBCode 与 HTML 标签
    public static func cleanMarkup(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else {
            return nil
        }
        for (regex, template) in markupRules {
            text = replace(text, using: regex, with: template)
        }
        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return normalized.isEmpty ? nil : normalized
    }

    /// 从远程 URL 下载并缓存封面图片到容器目录
    public static func cacheCoverImage(from urlString: String, into bottle: Bottle) async -> String? {
        guard let url = URL(string: urlString) else { return nil }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.setValue("Whisky/2.3.5", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            return nil
        }
        let rawExt = url.pathExtension.lowercased()
        let allowedExts: Set<String> = ["jpg", "jpeg", "png", "webp"]
        return saveCoverData(data, fileExtension: allowedExts.contains(rawExt) ? rawExt : "jpg", into: bottle)
    }

    /// 将本地选中的图片缓存到容器封面目录
    public static func cacheLocalCoverImage(from sourceURL: URL, into bottle: Bottle) -> String? {
        guard let data = try? Data(contentsOf: sourceURL) else { return nil }
        let ext = sourceURL.pathExtension.isEmpty ? "png" : sourceURL.pathExtension.lowercased()
        return saveCoverData(data, fileExtension: ext, into: bottle)
    }

    // MARK: - 私有辅助逻辑

    private static func findSteamAppId(near fileURL: URL) -> String? {
        var dir = fileURL.deletingLastPathComponent()
        for _ in 0..<4 {
            let appIdFile = dir.appending(path: "steam_appid.txt")
            if let text = try? String(contentsOf: appIdFile, encoding: .utf8) {
                let firstLine = text
                    .components(separatedBy: .newlines).first?
                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                if firstLine != "0",
                   (2...10).contains(firstLine.count),
                   firstLine.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) {
                    return firstLine
                }
            }
            let parent = dir.deletingLastPathComponent()
            if parent == dir { break }
            dir = parent
        }
        return nil
    }

    private static func extractDirectoryCandidates(from fileURL: URL) -> [String] {
        var results: [String] = []
        var dir = fileURL.deletingLastPathComponent()
        for _ in 0..<4 {
            let name = dir.lastPathComponent
            let lower = name.lowercased()
            if name.isEmpty || rootStopDirectories.contains(lower) { break }
            if !techSubdirectories.contains(lower) {
                results.append(name)
            }
            let parent = dir.deletingLastPathComponent()
            if parent == dir { break }
            dir = parent
        }
        return results
    }

    private static func extractPEVersionCandidates(from fileURL: URL) -> [String] {
        guard let pe = try? PEFile(url: fileURL) else { return [] }
        let strings = pe.versionInfoStrings()
        return [strings["ProductName"], strings["FileDescription"]].compactMap { raw in
            guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
                  value.count >= 2 else {
                return nil
            }
            let lower = value.lowercased()
            if genericEngineKeywords.contains(where: { lower.contains($0) }) { return nil }
            if genericExecutableNames.contains(lower) { return nil }
            return value
        }
    }

    private static func stripBracketedSegments(_ raw: String) -> String {
        var result = ""
        var depths = (square: 0, round: 0, corner: 0, fullRound: 0, curly: 0)
        for char in raw {
            switch char {
            case "[": depths.square += 1
            case "]": depths.square = max(0, depths.square - 1)
            case "(": depths.round += 1
            case ")": depths.round = max(0, depths.round - 1)
            case "【": depths.corner += 1
            case "】": depths.corner = max(0, depths.corner - 1)
            case "（": depths.fullRound += 1
            case "）": depths.fullRound = max(0, depths.fullRound - 1)
            case "{": depths.curly += 1
            case "}": depths.curly = max(0, depths.curly - 1)
            default:
                if depths == (0, 0, 0, 0, 0) { result.append(char) }
            }
        }
        return result
    }

    private static func splitCamelCase(_ text: String) -> String {
        let step1 = replace(text, using: camelLowerUpperRegex, with: "$1 $2")
        return replace(step1, using: camelUpperWordRegex, with: "$1 $2")
    }

    private static func stripTrailingNoiseTokens(_ text: String) -> String {
        let step1 = replace(text, using: englishNoiseRegex, with: " ")
        return replace(step1, using: chineseNoiseRegex, with: " ")
    }

    private static func extractCoreSubtitleHead(from title: String) -> String? {
        for separator in [" - ", " — ", ": ", "：", " ～"] {
            if let range = title.range(of: separator) {
                let head = String(title[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
                if head.count >= 2 && head != title { return head }
            }
        }
        return nil
    }

    private static let alphanumericSet = CharacterSet.alphanumerics
    private static let nonAlphanumericSet = CharacterSet.alphanumerics.inverted

    static func normalizeForMatch(_ text: String) -> String {
        let lower = text.lowercased()
        let scalars = lower.unicodeScalars.filter { alphanumericSet.contains($0) }
        return String(String.UnicodeScalarView(scalars))
    }

    private static func fuzzySimilarity(
        title: String,
        rawQuery: String,
        normalizedQuery normB: String,
        queryBigrams bigramsB: [String],
        queryTokens tokensB: Set<String>
    ) -> Double {
        let normA = normalizeForMatch(title)
        guard !normA.isEmpty, !normB.isEmpty else { return 0.0 }
        if normA == normB { return 1.0 }

        let (shortStr, longStr) = normA.count <= normB.count ? (normA, normB) : (normB, normA)
        let lengthRatio = Double(shortStr.count) / Double(longStr.count)
        if shortStr.count >= 2 && longStr.hasPrefix(shortStr) {
            return 0.86 + 0.12 * lengthRatio
        }
        if shortStr.count >= 2 && longStr.contains(shortStr) {
            return 0.72 + 0.16 * lengthRatio
        }

        let bigramsA = characterBigrams(normA)
        let dice = (!bigramsA.isEmpty && !bigramsB.isEmpty) ? bigramDiceScore(bigramsA, bigramsB) : 0.0
        let tokensA = normalizedTokens(title)
        let tokenScore = (!tokensA.isEmpty && !tokensB.isEmpty) ? tokenOverlapScore(tokensA, tokensB) : 0.0
        return max(dice, tokenScore)
    }

    private static func bigramDiceSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let bigramsA = characterBigrams(lhs)
        let bigramsB = characterBigrams(rhs)
        guard !bigramsA.isEmpty, !bigramsB.isEmpty else { return 0.0 }
        return bigramDiceScore(bigramsA, bigramsB)
    }

    private static func bigramDiceScore(_ bigramsA: [String], _ bigramsB: [String]) -> Double {
        var countsB: [String: Int] = [:]
        for gram in bigramsB { countsB[gram, default: 0] += 1 }
        var matches = 0
        for gram in bigramsA {
            if let count = countsB[gram], count > 0 {
                matches += 1
                countsB[gram] = count - 1
            }
        }
        return (2.0 * Double(matches)) / Double(bigramsA.count + bigramsB.count)
    }

    private static func characterBigrams(_ text: String) -> [String] {
        let chars = Array(text)
        guard chars.count >= 2 else { return chars.isEmpty ? [] : [text] }
        return (0..<(chars.count - 1)).map { String([chars[$0], chars[$0 + 1]]) }
    }

    private static func normalizedTokens(_ text: String) -> Set<String> {
        Set(text.lowercased().components(separatedBy: nonAlphanumericSet).filter { $0.count >= 2 })
    }

    private static func tokenOverlapSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let tokensA = normalizedTokens(lhs)
        let tokensB = normalizedTokens(rhs)
        guard !tokensA.isEmpty, !tokensB.isEmpty else { return 0.0 }
        return tokenOverlapScore(tokensA, tokensB)
    }

    private static func tokenOverlapScore(_ tokensA: Set<String>, _ tokensB: Set<String>) -> Double {
        let inter = Double(tokensA.intersection(tokensB).count)
        let denom = Double(max(tokensA.count, tokensB.count))
        return (inter / denom) * 0.85
    }

    // 所有正则均为编译期固定模式，启动后静态编译一次，避免加锁查字典开销
    private static let versionTokenRegex = try? NSRegularExpression(
        pattern: "(?i)\\b(?:v|ver|version|build|patch|rev)\\.?\\s*\\d+(?:[.\\-_]\\d+)*[a-z]?\\b"
    )
    private static let dottedNumberRegex = try? NSRegularExpression(pattern: "\\b\\d+\\.\\d+(?:\\.\\d+)*\\b")
    private static let dlsiteIdRegex = try? NSRegularExpression(pattern: "(?i)\\b(?:RJ|VJ|RE)\\d{4,}\\b")
    private static let camelLowerUpperRegex = try? NSRegularExpression(pattern: "([a-z0-9])([A-Z])")
    private static let camelUpperWordRegex = try? NSRegularExpression(pattern: "([A-Z]+)([A-Z][a-z])")
    private static let englishNoiseRegex = try? NSRegularExpression(
        pattern: "(?i)\\b(?:win64|win32|x64|x86|amd64|shipping|dx11|dx12|chs|cht|cn|jp|eng|" +
            "multi\\d*|steam|gog|dlsite|repack|portable|goty|deluxe|ultimate|edition|remastered|" +
            "codex|rune|tenoke|flt|elamigos|fitgirl|dodi|goldberg|ali213|3dm|3dmgame)\\b"
    )
    private static let chineseNoiseRegex = try? NSRegularExpression(
        pattern: "(?:免安装.*|绿色版|简体中文.*|繁体中文.*|官方中文.*|中文版|汉化.*|" +
            "完整版|豪华版|年度版|典藏版|整合版|学习版|正式版|全\\s*DLC.*|附攻略.*)$"
    )
    private static let markupRules: [(regex: NSRegularExpression?, template: String)] = [
        (try? NSRegularExpression(pattern: "(?i)<br\\s*/?>", options: [.dotMatchesLineSeparators]), "\n"),
        (
            try? NSRegularExpression(pattern: "(?i)\\[url=[^\\]]+\\](.*?)\\[/url\\]", options: [.dotMatchesLineSeparators]),
            "$1"
        ),
        (
            try? NSRegularExpression(
                pattern: "(?i)\\[(?:b|i|u|s|quote|code|spoiler|raw)\\]",
                options: [.dotMatchesLineSeparators]
            ),
            ""
        ),
        (
            try? NSRegularExpression(
                pattern: "(?i)\\[/(?:b|i|u|s|quote|code|spoiler|raw)\\]",
                options: [.dotMatchesLineSeparators]
            ),
            ""
        ),
        (try? NSRegularExpression(pattern: "<[^>]+>", options: [.dotMatchesLineSeparators]), "")
    ]

    private static func replace(
        _ input: String,
        using regex: NSRegularExpression?,
        with template: String
    ) -> String {
        guard let regex else { return input }
        let range = NSRange(input.startIndex..<input.endIndex, in: input)
        return regex.stringByReplacingMatches(in: input, range: range, withTemplate: template)
    }

    /// 判断标题在目标系统语言下是否必须使用非拉丁文字（用于区分专有拉丁标题与未翻译英文标题）
    static func titleRequiresNonLatinScript(for language: PreferredMetadataLanguage) -> Bool {
        switch language {
        case .zhHans, .zhHant, .ja, .ko:
            return true
        case let .other(code):
            return ["ru", "uk", "th", "ar"].contains(code.lowercased())
        case .en:
            return false
        }
    }

    /// 判断文本是否匹配目标系统语言（可选择是否允许简繁中文互备）
    public static func matchesPreferredLanguage(
        _ text: String,
        language: PreferredMetadataLanguage,
        allowChineseVariantFallback: Bool = true
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        let flags = scriptFlags(for: trimmed)

        switch language {
        case .ja:
            if flags.kana { return true }
            return NLLanguageRecognizer.dominantLanguage(for: trimmed) == .japanese
        case .ko:
            return flags.hangul
        case .zhHans, .zhHant:
            guard flags.han, !flags.kana, !flags.hangul else { return false }
            if allowChineseVariantFallback { return true }
            let dominant = NLLanguageRecognizer.dominantLanguage(for: trimmed)
            if language == .zhHans {
                return dominant != .traditionalChinese
            }
            return dominant != .simplifiedChinese
        case .en:
            guard !flags.hasNonLatinScript else { return false }
            guard trimmed.count >= 16 else { return true }
            let dominant = NLLanguageRecognizer.dominantLanguage(for: trimmed)
            return dominant == nil || dominant == .english
        case let .other(rawCode):
            return matchesOtherLanguage(trimmed, code: rawCode.lowercased(), flags: flags)
        }
    }

    private struct ScriptFlags {
        var han = false
        var kana = false
        var hangul = false
        var cyrillic = false
        var arabic = false
        var thai = false

        var hasNonLatinScript: Bool {
            han || kana || hangul || cyrillic || arabic || thai
        }
    }

    private static func scriptFlags(for text: String) -> ScriptFlags {
        var flags = ScriptFlags()
        for scalar in text.unicodeScalars {
            let val = scalar.value
            if (0x4E00...0x9FFF).contains(val) || (0x3400...0x4DBF).contains(val) {
                flags.han = true
            } else if (0x3040...0x30FF).contains(val) {
                flags.kana = true
            } else if (0xAC00...0xD7AF).contains(val)
                || (0x1100...0x11FF).contains(val)
                || (0x3130...0x318F).contains(val) {
                flags.hangul = true
            } else if (0x0400...0x04FF).contains(val) {
                flags.cyrillic = true
            } else if (0x0600...0x06FF).contains(val) {
                flags.arabic = true
            } else if (0x0E00...0x0E7F).contains(val) {
                flags.thai = true
            }
        }
        return flags
    }

    private static func matchesOtherLanguage(
        _ text: String,
        code: String,
        flags: ScriptFlags
    ) -> Bool {
        if code == "ru" || code == "uk" {
            guard flags.cyrillic else { return false }
            guard text.count >= 16 else { return true }
            let dominant = NLLanguageRecognizer.dominantLanguage(for: text)
            return dominant == nil || dominant == NLLanguage(rawValue: code)
        }
        if code == "th" { return flags.thai }
        if code == "ar" { return flags.arabic }
        guard !flags.han, !flags.kana, !flags.hangul, !flags.cyrillic else {
            return false
        }
        let target = NLLanguage(rawValue: code)
        return NLLanguageRecognizer.dominantLanguage(for: text) == target
    }

    private static func saveCoverData(_ data: Data, fileExtension: String, into bottle: Bottle) -> String? {
        // 单次通过 ImageIO 校验图片有效性并在超限时生成缩放 JPEG，避免先用 NSImage 整图解码再二次解析
        guard let prepared = prepareCoverData(from: data, fileExtension: fileExtension, maxDimension: 1000) else {
            return nil
        }
        let folder = bottle.coversFolderURL
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let fileName = "\(UUID().uuidString).\(prepared.fileExtension)"
            try prepared.data.write(to: folder.appending(path: fileName), options: .atomic)
            return fileName
        } catch {
            return nil
        }
    }

    private static func prepareCoverData(
        from data: Data,
        fileExtension: String,
        maxDimension: CGFloat
    ) -> (data: Data, fileExtension: String)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let pixelWidth = properties[kCGImagePropertyPixelWidth] as? CGFloat,
              let pixelHeight = properties[kCGImagePropertyPixelHeight] as? CGFloat,
              pixelWidth > 0, pixelHeight > 0 else {
            return nil
        }
        guard max(pixelWidth, pixelHeight) > maxDimension else {
            return (data, fileExtension)
        }
        // 使用 ImageIO 直接解码缩略图，避免 NSImage -> TIFF -> Bitmap 的多倍内存往返
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: Int(maxDimension)
        ]
        guard let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary),
              let output = CFDataCreateMutable(nil, 0),
              let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
            return (data, fileExtension)
        }
        let compressionOptions: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.88]
        CGImageDestinationAddImage(destination, thumbnail, compressionOptions as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return (data, fileExtension)
        }
        return (output as Data, "jpg")
    }
}
