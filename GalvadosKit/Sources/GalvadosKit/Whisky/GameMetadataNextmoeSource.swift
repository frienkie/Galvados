//
//  GameMetadataNextmoeSource.swift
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

/// 解析后的 NextMoe 作品详情与跨源关联 ID
struct NextmoeResolvedWork: Sendable {
    let candidate: GameMetadataCandidate
    let vndbId: String?
    let bgmId: String?
}

/// NextMoe (Kungal) 公开多语言目录适配器，支持跨站关联 ID 与简繁/日/英简介提取
enum GameMetadataNextmoeSource {
    private static let baseURL = "https://api.nextmoe.dev/v2/catalog"

    static func search(
        query: String,
        language: PreferredMetadataLanguage,
        limit: Int = 5
    ) async -> [NextmoeResolvedWork] {
        let works = await searchWorksRaw(query: query, language: language, limit: limit)
        return works.map { transformWork($0, language: language) }
    }

    static func fetchById(
        _ id: String,
        language: PreferredMetadataLanguage
    ) async -> NextmoeResolvedWork? {
        var components = URLComponents(string: "\(baseURL)/works/\(id)")
        components?.queryItems = [
            URLQueryItem(name: "include", value: "titles,refs,intros,companies,ratings,tags,releases"),
            URLQueryItem(
                name: "fields",
                value: "medium,display_name,latin,localized,olang,cover,titles,refs,intros,companies,ratings,tags,releases"
            ),
            URLQueryItem(name: "nsfw", value: "true"),
            URLQueryItem(name: "spoiler", value: "none")
        ]
        guard let url = components?.url,
              let data = await getData(
                  url: url,
                  language: language,
                  timeoutInterval: GameMetadataSources.detailTimeout
              ),
              let work = try? JSONDecoder().decode(NextmoeWorkDTO.self, from: data),
              isGameWork(work) else {
            return nil
        }
        return transformWork(work, language: language)
    }

    /// 根据 VNDB ID 或多语言标题在 NextMoe 中精确匹配对应作品（用于点选 VNDB 候选时的语言增强）
    static func findMatchingWork(
        forVndbId vndbId: String?,
        queries: [String],
        language: PreferredMetadataLanguage
    ) async -> NextmoeResolvedWork? {
        let normalizedVndb = vndbId?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var candidates: [NextmoeWorkDTO] = []
        var seenIds = Set<String>()

        for query in queries.prefix(2) {
            let hits = await searchWorksRaw(query: query, language: language, limit: 8)
            var newHits: [NextmoeWorkDTO] = []
            for work in hits where seenIds.insert(work.id).inserted {
                candidates.append(work)
                newHits.append(work)
            }
            if let normalizedVndb,
               let exactByRef = newHits.first(where: { extractRefs($0).vndbId == normalizedVndb }) {
                let resolved = transformWork(exactByRef, language: language)
                if resolved.candidate.metadata.summary != nil {
                    return resolved
                }
                return await fetchById(exactByRef.id, language: language) ?? resolved
            }
        }

        if let bestHit = pickBestTitleHit(in: candidates, queries: queries) {
            let resolved = transformWork(bestHit, language: language)
            if resolved.candidate.metadata.summary != nil {
                return resolved
            }
            return await fetchById(bestHit.id, language: language) ?? resolved
        }
        return nil
    }

    private static func searchWorksRaw(
        query: String,
        language: PreferredMetadataLanguage,
        limit: Int
    ) async -> [NextmoeWorkDTO] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var components = URLComponents(string: "\(baseURL)/works")
        // 仅在列表请求内联 titles/companies/refs/intros，避免额外 Hop 2；
        // 不加入 releases（HTTP 400）或 tags/ratings（显著拖慢后端列表接口）
        components?.queryItems = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "nsfw", value: "true"),
            URLQueryItem(name: "spoiler", value: "none"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "include", value: "titles,companies,refs,intros"),
            URLQueryItem(
                name: "fields",
                value: "medium,display_name,latin,localized,olang,cover,titles,companies,refs,intros"
            )
        ]
        guard let url = components?.url,
              let data = await getData(
                  url: url,
                  language: language,
                  timeoutInterval: GameMetadataSources.searchTimeout
              ),
              let resp = try? JSONDecoder().decode(NextmoeListDTO.self, from: data) else {
            return []
        }
        return resp.items.filter(isGameWork)
    }

    private static func pickBestTitleHit(in works: [NextmoeWorkDTO], queries: [String]) -> NextmoeWorkDTO? {
        var bestWork: NextmoeWorkDTO?
        var bestScore = 0.0
        for work in works {
            let titles = collectAllTitles(work)
            for query in queries {
                for title in titles {
                    let score = GameMetadataExtractor.fuzzySimilarity(query, title)
                    if score > bestScore {
                        bestScore = score
                        bestWork = work
                    }
                }
            }
        }
        return bestScore >= 0.70 ? bestWork : nil
    }

    private static func transformWork(
        _ work: NextmoeWorkDTO,
        language: PreferredMetadataLanguage
    ) -> NextmoeResolvedWork {
        let originalTitle = resolveOriginalTitle(work)
        let chineseTitle = resolveChineseTitle(work, language: language)
        let preferredTitle = resolvePreferredTitle(work, language: language, fallback: originalTitle)
        let summary = resolvePreferredIntro(work, language: language)
        let developers = (work.companies ?? [])
            .filter { $0.attributionRole == "developer" }
            .map { $0.displayName.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seenDevs = Set<String>()
        let uniqueDevs = developers.filter { seenDevs.insert($0).inserted }
        let releaseDate = resolveFormalReleaseDate(work)
        let score = work.ratings?.first(where: { $0.source == "nextmoe" })?.score
        let tags = (work.tags ?? [])
            .filter { $0.tier != "hidden" && ($0.spoiler ?? "none") == "none" }
            .map(\.displayName)
        let refs = extractRefs(work)

        let metadata = GameMetadata(
            originalName: originalTitle,
            chineseName: chineseTitle,
            localizedName: preferredTitle,
            developer: uniqueDevs.isEmpty ? nil : uniqueDevs.joined(separator: "/"),
            releaseDate: releaseDate,
            score: score,
            summary: summary,
            tags: Array(tags.prefix(20)),
            coverURL: work.cover?.url,
            source: .kun,
            externalId: work.id
        )
        let candidate = GameMetadataCandidate(
            id: "kun:\(work.id)",
            displayName: preferredTitle,
            metadata: metadata,
            aliases: collectAllTitles(work)
        )
        return NextmoeResolvedWork(candidate: candidate, vndbId: refs.vndbId, bgmId: refs.bgmId)
    }

    private static func resolveOriginalTitle(_ work: NextmoeWorkDTO) -> String {
        let olang = work.olang?.lowercased()
        if let official = work.titles?.first(where: {
            $0.lang.lowercased() == olang && $0.titleKind == "official" && $0.isMachine != true && $0.title.trimmedNonEmpty != nil
        })?.title {
            return official.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return work.displayName.trimmedNonEmpty ?? work.id
    }

    private static func resolveChineseTitle(_ work: NextmoeWorkDTO, language: PreferredMetadataLanguage) -> String? {
        let keys = language == .zhHant ? ["zh-Hant", "zh-Hans"] : ["zh-Hans", "zh-Hant"]
        for key in keys {
            if let val = work.localized?[key]?.value.trimmedNonEmpty { return val }
        }
        return work.titles?.first(where: { $0.lang.lowercased().hasPrefix("zh") }).flatMap { $0.title.trimmedNonEmpty }
    }

    private static func resolvePreferredTitle(
        _ work: NextmoeWorkDTO,
        language: PreferredMetadataLanguage,
        fallback: String
    ) -> String {
        for prefix in language.introLanguagePrefixes {
            if let matched = work.localized?.first(where: { $0.key.lowercased() == prefix })?.value.value,
               let valid = matched.trimmedNonEmpty {
                return valid
            }
            if let matchedTitle = work.titles?.first(where: { $0.lang.lowercased().hasPrefix(prefix) })?.title,
               let valid = matchedTitle.trimmedNonEmpty {
                return valid
            }
        }
        return fallback
    }

    private static func resolvePreferredIntro(
        _ work: NextmoeWorkDTO,
        language: PreferredMetadataLanguage
    ) -> String? {
        let intros = (work.intros ?? []).map { (lang: $0.lang, value: $0.value, isMachine: $0.isMachine) }
        return resolvePreferredIntro(from: intros, language: language)
    }

    static func resolvePreferredIntro(
        from intros: [(lang: String, value: String, isMachine: Bool?)],
        language: PreferredMetadataLanguage
    ) -> String? {
        let validIntros = intros.filter { $0.value.trimmedNonEmpty != nil }
        guard !validIntros.isEmpty else { return nil }

        // 目标语言（含机翻）始终优先于英文兜底，避免英文人工简介抢占中文/日文机翻简介
        let targetPrefixes = language == .en
            ? ["en"]
            : language.introLanguagePrefixes.filter { $0 != "en" }
        let fallbackPrefixes = language == .en ? [] : ["en"]

        for prefixes in [targetPrefixes, fallbackPrefixes] where !prefixes.isEmpty {
            for preferNonMachine in [true, false] {
                for prefix in prefixes {
                    if let hit = validIntros.first(where: {
                        $0.lang.lowercased().hasPrefix(prefix) && (!preferNonMachine || $0.isMachine != true)
                    }) {
                        return GameMetadataExtractor.cleanMarkup(hit.value)
                    }
                }
            }
        }
        return nil
    }

    private static func resolveFormalReleaseDate(_ work: NextmoeWorkDTO) -> String? {
        let allowed: Set<String> = ["default", "digital", "physical"]
        let dates = (work.releases ?? [])
            .filter { allowed.contains($0.releaseKind ?? "") }
            .compactMap(\.date)
            .filter(isISODate)
            .sorted()
        return dates.first
    }

    private static func isISODate(_ value: String) -> Bool {
        let utf8 = Array(value.utf8)
        guard utf8.count == 10, utf8[4] == UInt8(ascii: "-"), utf8[7] == UInt8(ascii: "-") else {
            return false
        }
        for (index, byte) in utf8.enumerated() where index != 4 && index != 7 {
            guard byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") else { return false }
        }
        return true
    }

    private static func extractRefs(_ work: NextmoeWorkDTO) -> (vndbId: String?, bgmId: String?) {
        var vndbIds = Set<String>()
        var bgmIds = Set<String>()
        for ref in work.refs ?? [] {
            let val = ref.externalId.trimmingCharacters(in: .whitespacesAndNewlines)
            if ref.source == "vndb", GameMetadataSources.isVNDBIdentifier(val) {
                vndbIds.insert(val.lowercased())
            } else if ref.source == "bangumi", GameMetadataSources.isAllASCIIDigits(val) {
                bgmIds.insert(val)
            }
        }
        return (vndbIds.count == 1 ? vndbIds.first : nil, bgmIds.count == 1 ? bgmIds.first : nil)
    }

    private static func collectAllTitles(_ work: NextmoeWorkDTO) -> [String] {
        var titles: [String] = []
        if let dn = work.displayName.trimmedNonEmpty { titles.append(dn) }
        if let latin = work.latin.trimmedNonEmpty { titles.append(latin) }
        for item in work.localized?.values ?? Dictionary<String, NextmoeLocalizedTextDTO>().values {
            if let val = item.value.trimmedNonEmpty { titles.append(val) }
        }
        for item in work.titles ?? [] {
            if let t = item.title.trimmedNonEmpty { titles.append(t) }
            if let l = item.latin.trimmedNonEmpty { titles.append(l) }
        }
        return Array(Set(titles))
    }

    private static func isGameWork(_ work: NextmoeWorkDTO) -> Bool {
        work.medium == "galgame" || work.medium == "doujin_game"
    }

    private static func getData(
        url: URL,
        language: PreferredMetadataLanguage,
        timeoutInterval: TimeInterval = GameMetadataSources.detailTimeout
    ) async -> Data? {
        await GameMetadataSources.getRequest(
            url: url,
            headers: [
                "Accept": "application/json",
                "Accept-Language": language.acceptLanguageHeader
            ],
            timeoutInterval: timeoutInterval
        )
    }
}

private struct NextmoeListDTO: Decodable { let items: [NextmoeWorkDTO] }
private struct NextmoeWorkDTO: Decodable {
    let id: String; let medium: String?; let displayName: String; let latin: String?
    let localized: [String: NextmoeLocalizedTextDTO]?; let olang: String?
    let cover: NextmoeCoverDTO?; let titles: [NextmoeTitleDTO]?; let refs: [NextmoeRefDTO]?
    let intros: [NextmoeIntroDTO]?; let companies: [NextmoeCompanyDTO]?
    let ratings: [NextmoeRatingDTO]?; let releases: [NextmoeReleaseDTO]?; let tags: [NextmoeTagDTO]?
    enum CodingKeys: String, CodingKey {
        case id, medium, latin, localized, olang, cover, titles, refs, intros, companies, ratings, releases, tags
        case displayName = "display_name"
    }
}
private struct NextmoeLocalizedTextDTO: Decodable { let value: String }
private struct NextmoeCoverDTO: Decodable { let url: String? }
private struct NextmoeTitleDTO: Decodable {
    let lang: String; let title: String; let latin: String?; let titleKind: String?; let isMachine: Bool?
    enum CodingKeys: String, CodingKey {
        case lang, title, latin; case titleKind = "title_kind"; case isMachine = "is_machine"
    }
}
private struct NextmoeRefDTO: Decodable {
    let source: String; let externalId: String
    enum CodingKeys: String, CodingKey { case source; case externalId = "external_id" }
}
private struct NextmoeIntroDTO: Decodable {
    let lang: String; let value: String; let isMachine: Bool?
    enum CodingKeys: String, CodingKey { case lang, value; case isMachine = "is_machine" }
}
private struct NextmoeCompanyDTO: Decodable {
    let displayName: String; let attributionRole: String?
    enum CodingKeys: String, CodingKey { case displayName = "display_name"; case attributionRole = "attribution_role" }
}
private struct NextmoeRatingDTO: Decodable { let source: String; let score: Double? }
private struct NextmoeReleaseDTO: Decodable {
    let date: String?; let releaseKind: String?
    enum CodingKeys: String, CodingKey { case date; case releaseKind = "release_kind" }
}
private struct NextmoeTagDTO: Decodable {
    let displayName: String; let tier: String?; let spoiler: String?
    enum CodingKeys: String, CodingKey { case displayName = "display_name"; case tier, spoiler }
}
