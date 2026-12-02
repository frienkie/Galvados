//
//  GameMetadataSteamSource.swift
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

import Foundation

/// 基于 macOS 系统首选语言映射的数据源请求语言策略（支持简繁互备，最终回退英文）
public enum PreferredMetadataLanguage: Equatable, Sendable {
    case zhHans
    case zhHant
    case ja
    case ko
    case en
    case other(String)

    /// 读取当前系统首选语言
    public static func current() -> PreferredMetadataLanguage {
        let raw = (Locale.preferredLanguages.first ?? "en").lowercased()
        if raw.hasPrefix("zh-hant") || raw.hasPrefix("zh-tw") || raw.hasPrefix("zh-hk") {
            return .zhHant
        }
        if raw.hasPrefix("zh") { return .zhHans }
        if raw.hasPrefix("ja") { return .ja }
        if raw.hasPrefix("ko") { return .ko }
        if raw.hasPrefix("en") { return .en }
        let code = raw.split(separator: "-").first.map(String.init) ?? "en"
        return .other(code)
    }

    public var isChinese: Bool { self == .zhHans || self == .zhHant }
    public var isJapanese: Bool { self == .ja }

    private static let isoToSteamCode: [String: String] = [
        "zh-hans": "schinese",
        "zh-hant": "tchinese",
        "ja": "japanese",
        "ko": "koreana",
        "en": "english",
        "fr": "french",
        "de": "german",
        "es": "spanish",
        "ru": "russian",
        "pt": "portuguese",
        "it": "italian",
        "th": "thai",
        "pl": "polish",
        "tr": "turkish",
        "vi": "vietnamese",
        "nl": "dutch",
        "uk": "ukrainian",
        "cs": "czech",
        "da": "danish",
        "fi": "finnish",
        "ro": "romanian",
        "ar": "arabic"
    ]

    var isoLanguageCode: String {
        switch self {
        case .zhHans: return "zh-Hans"
        case .zhHant: return "zh-Hant"
        case .ja: return "ja"
        case .ko: return "ko"
        case .en: return "en"
        case let .other(code): return code.lowercased()
        }
    }

    var steamLanguageCode: String {
        Self.isoToSteamCode[isoLanguageCode.lowercased()] ?? "english"
    }

    static func from(steamLanguageCode: String) -> PreferredMetadataLanguage {
        let lower = steamLanguageCode.lowercased()
        guard let iso = Self.isoToSteamCode.first(where: { $0.value == lower })?.key else {
            return .en
        }
        switch iso {
        case "zh-hans": return .zhHans
        case "zh-hant": return .zhHant
        case "ja": return .ja
        case "ko": return .ko
        case "en": return .en
        default: return .other(iso)
        }
    }

    /// Steam 商店页语言回退链（繁中缺失时先试简中再回退英文）
    var steamLanguageFallbackCodes: [String] {
        switch self {
        case .zhHant: return ["tchinese", "schinese", "english"]
        case .zhHans: return ["schinese", "tchinese", "english"]
        case .ja: return ["japanese", "english"]
        case .ko: return ["koreana", "english"]
        case .en: return ["english"]
        case .other: return [steamLanguageCode, "english"]
        }
    }

    /// HTTP Accept-Language 请求头
    var acceptLanguageHeader: String {
        switch self {
        case .zhHant: return "zh-Hant,zh-Hans;q=0.9,zh;q=0.8,en;q=0.7"
        case .zhHans: return "zh-Hans,zh-CN;q=0.9,zh-Hant;q=0.8,en;q=0.7"
        case .ja: return "ja,en;q=0.8"
        case .ko: return "ko,en;q=0.8"
        case .en: return "en-US,en;q=0.9"
        case let .other(code): return "\(code),en;q=0.8"
        }
    }

    /// 多语言简介前缀匹配顺序
    var introLanguagePrefixes: [String] {
        switch self {
        case .zhHant: return ["zh-hant", "zh-tw", "zh-hk", "zh-hans", "zh-cn", "zh", "en"]
        case .zhHans: return ["zh-hans", "zh-cn", "zh-hant", "zh-tw", "zh", "en"]
        case .ja: return ["ja", "en"]
        case .ko: return ["ko", "en"]
        case .en: return ["en"]
        case let .other(code): return [code, "en"]
        }
    }

    /// VNDB 标题优先序列：系统语言优先，其次英文兜底
    var vndbLanguageCodes: [String] {
        switch self {
        case .zhHans: return ["zh-Hans", "zh", "zh-Hant", "en"]
        case .zhHant: return ["zh-Hant", "zh", "zh-Hans", "en"]
        case .ja: return ["ja", "en"]
        case .ko: return ["ko", "en"]
        case .en: return ["en"]
        case let .other(code): return [code, "en"]
        }
    }

    /// DLsite Locale 优先序列：系统语言优先（简繁互备），其次英文兜底
    var dlsiteLocales: [String] {
        switch self {
        case .zhHans: return ["zh_CN", "zh_TW", "en_US"]
        case .zhHant: return ["zh_TW", "zh_CN", "en_US"]
        case .ja: return ["ja_JP", "en_US"]
        case .ko: return ["ko_KR", "en_US"]
        case .en: return ["en_US"]
        default: return ["en_US"]
        }
    }
}

/// Steam Store 公开多语言接口适配器（支持简繁互备、英文兜底与竖版封面检测）
enum GameMetadataSteamSource {
    private static let userAgent = "Whisky/2.3.5 (https://github.com/Whisky-App/Whisky)"

    static func search(
        query: String,
        language: PreferredMetadataLanguage,
        limit: Int = 5
    ) async -> [GameMetadataCandidate] {
        var items: [SteamSearchItem] = []
        for langCode in language.steamLanguageFallbackCodes {
            items = await searchRaw(query: query, steamLang: langCode)
            if !items.isEmpty { break }
        }
        let topItems = Array(items.prefix(limit))
        guard !topItems.isEmpty else { return [] }

        let detailIndices = min(2, topItems.count)
        let detailed = await withTaskGroup(of: (Int, GameMetadataCandidate?).self) { group in
            for idx in 0..<detailIndices {
                let item = topItems[idx]
                group.addTask {
                    let full = await fetchByAppId(String(item.id), language: language)
                    return (idx, full)
                }
            }
            var map: [Int: GameMetadataCandidate] = [:]
            for await (idx, candidate) in group {
                if let candidate { map[idx] = candidate }
            }
            return map
        }

        var results: [GameMetadataCandidate] = []
        for (idx, item) in topItems.enumerated() {
            if let full = detailed[idx] {
                results.append(full)
            } else {
                let meta = GameMetadata(
                    originalName: item.name,
                    localizedName: item.name,
                    coverURL: item.tinyImage,
                    source: .steam,
                    externalId: String(item.id)
                )
                results.append(GameMetadataCandidate(id: "steam:\(item.id)", displayName: item.name, metadata: meta))
            }
        }
        return results
    }

    static func fetchByAppId(
        _ appId: String,
        language: PreferredMetadataLanguage
    ) async -> GameMetadataCandidate? {
        var primaryData: SteamAppData?
        var matchedLang: String?
        var fallbackData: SteamAppData?
        var fallbackLang: String?

        for langCode in language.steamLanguageFallbackCodes {
            guard let fetched = await fetchAppDetails(appId: appId, steamLang: langCode) else { continue }
            if fallbackData == nil {
                fallbackData = fetched
                fallbackLang = langCode
            }
            if let desc = nonEmpty(fetched.shortDescription) {
                let targetLang = PreferredMetadataLanguage.from(steamLanguageCode: langCode)
                let matchesTarget = langCode == "english"
                    || GameMetadataExtractor.matchesPreferredLanguage(
                        desc,
                        language: targetLang,
                        allowChineseVariantFallback: false
                    )
                if matchesTarget {
                    primaryData = fetched
                    matchedLang = langCode
                    break
                }
            }
        }

        if primaryData == nil {
            primaryData = fallbackData
            matchedLang = fallbackLang
        }

        let headerFallback = primaryData?.headerImage
        let shouldFetchEnglish = matchedLang != "english"
        async let englishTask: SteamAppData? = shouldFetchEnglish
            ? fetchAppDetails(appId: appId, steamLang: "english")
            : nil
        async let coverTask: String? = resolveBestCoverURL(appId: appId, headerFallback: headerFallback)
        let (englishData, resolvedCover) = await (englishTask, coverTask)

        guard let chosen = primaryData ?? englishData else { return nil }
        let displayTitle = nonEmpty(chosen.name) ?? nonEmpty(englishData?.name) ?? appId
        let summary = GameMetadataExtractor.cleanMarkup(
            nonEmpty(chosen.shortDescription) ?? nonEmpty(englishData?.shortDescription)
        )
        let score = (chosen.metacritic?.score ?? englishData?.metacritic?.score).map { Double($0) / 10.0 }
        let tags = (chosen.genres ?? englishData?.genres ?? []).compactMap(\.description)
        let developers = (chosen.developers ?? englishData?.developers ?? []).filter { !$0.isEmpty }
        let cover = resolvedCover ?? englishData?.headerImage

        let metadata = GameMetadata(
            originalName: nonEmpty(englishData?.name) ?? displayTitle,
            chineseName: language.isChinese && matchedLang != "english" ? nonEmpty(chosen.name) : nil,
            localizedName: displayTitle,
            developer: developers.isEmpty ? nil : developers.joined(separator: "/"),
            releaseDate: chosen.releaseDate?.date ?? englishData?.releaseDate?.date,
            score: score,
            summary: summary,
            tags: Array(tags.prefix(15)),
            coverURL: cover,
            source: .steam,
            externalId: appId
        )
        let aliases = [englishData?.name, chosen.name].compactMap { $0 }
        return GameMetadataCandidate(
            id: "steam:\(appId)",
            displayName: displayTitle,
            metadata: metadata,
            aliases: aliases
        )
    }

    private static func searchRaw(query: String, steamLang: String) async -> [SteamSearchItem] {
        var components = URLComponents(string: "https://store.steampowered.com/api/storesearch/")
        components?.queryItems = [
            URLQueryItem(name: "term", value: query),
            URLQueryItem(name: "l", value: steamLang),
            URLQueryItem(name: "cc", value: "US")
        ]
        guard let url = components?.url, let data = await getData(url: url),
              let resp = try? JSONDecoder().decode(SteamSearchResponse.self, from: data) else {
            return []
        }
        return resp.items
    }

    private static func fetchAppDetails(appId: String, steamLang: String) async -> SteamAppData? {
        var components = URLComponents(string: "https://store.steampowered.com/api/appdetails")
        components?.queryItems = [
            URLQueryItem(name: "appids", value: appId),
            URLQueryItem(name: "l", value: steamLang)
        ]
        guard let url = components?.url, let data = await getData(url: url),
              let map = try? JSONDecoder().decode([String: SteamAppDetailsEntry].self, from: data),
              let entry = map[appId], entry.success else {
            return nil
        }
        return entry.data
    }

    private static func resolveBestCoverURL(appId: String, headerFallback: String?) async -> String? {
        let portraitURLString =
            "https://shared.cloudflare.steamstatic.com/store_item_assets/steam/apps/\(appId)/library_600x900_2x.jpg"
        if let portraitURL = URL(string: portraitURLString) {
            var request = URLRequest(url: portraitURL)
            request.httpMethod = "HEAD"
            request.timeoutInterval = 4
            if let (_, response) = try? await URLSession.shared.data(for: request),
               let httpResponse = response as? HTTPURLResponse,
               (200..<300).contains(httpResponse.statusCode) {
                return portraitURLString
            }
        }
        return headerFallback
    }

    private static func getData(url: URL) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            return nil
        }
        return data
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

private struct SteamSearchResponse: Decodable { let items: [SteamSearchItem] }
private struct SteamSearchItem: Decodable {
    let id: Int; let name: String; let tinyImage: String?
    enum CodingKeys: String, CodingKey { case id, name; case tinyImage = "tiny_image" }
}
private struct SteamAppDetailsEntry: Decodable { let success: Bool; let data: SteamAppData? }
private struct SteamAppData: Decodable {
    let name: String?; let shortDescription: String?; let headerImage: String?
    let developers: [String]?; let releaseDate: SteamReleaseDate?; let metacritic: SteamMetacritic?
    let genres: [SteamGenre]?
    enum CodingKeys: String, CodingKey {
        case name, developers, metacritic, genres
        case shortDescription = "short_description"; case headerImage = "header_image"
        case releaseDate = "release_date"
    }
}
private struct SteamReleaseDate: Decodable { let date: String? }
private struct SteamMetacritic: Decodable { let score: Int? }
private struct SteamGenre: Decodable { let description: String? }
