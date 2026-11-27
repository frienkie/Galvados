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
    private static let userAgent = "Whisky/2.3.5 (https://github.com/Whisky-App/Whisky)"

    static func search(
        query: String,
        language: PreferredMetadataLanguage,
        limit: Int = 5
    ) async -> [NextmoeResolvedWork] {
        let works = await searchWorksRaw(query: query, language: language, limit: limit, includeRefs: true)
        guard !works.isEmpty else { return [] }

        let detailCount = min(2, works.count)
        let detailed = await withTaskGroup(of: (Int, NextmoeResolvedWork?).self) { group in
            for index in 0..<detailCount {
                let workId = works[index].id
                group.addTask {
                    let full = await fetchById(workId, language: language)
                    return (index, full)
                }
            }
            var map: [Int: NextmoeResolvedWork] = [:]
            for await (index, resolved) in group {
                if let resolved { map[index] = resolved }
            }
            return map
        }

        return works.enumerated().map { index, work in
            detailed[index] ?? transformWork(work, language: language)
        }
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
              let data = await getData(url: url, language: language),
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
            let hits = await searchWorksRaw(query: query, language: language, limit: 8, includeRefs: true)
            for work in hits where seenIds.insert(work.id).inserted {
                candidates.append(work)
            }
            if let normalizedVndb,
               let exactByRef = candidates.first(where: { extractRefs($0).vndbId == normalizedVndb }) {
                return await fetchById(exactByRef.id, language: language)
            }
        }

        if let bestHit = pickBestTitleHit(in: candidates, queries: queries) {
            return await fetchById(bestHit.id, language: language)
        }
        return nil
    }

    private static func searchWorksRaw(
        query: String,
        language: PreferredMetadataLanguage,
        limit: Int,
        includeRefs: Bool
    ) async -> [NextmoeWorkDTO] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        var components = URLComponents(string: "\(baseURL)/works")
        let includeVal = includeRefs ? "titles,companies,refs" : "titles,companies"
        let fieldsVal = "medium,display_name,latin,localized,olang,cover,titles,companies"
            + (includeRefs ? ",refs" : "")
        components?.queryItems = [
            URLQueryItem(name: "q", value: trimmed),
            URLQueryItem(name: "nsfw", value: "true"),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "include", value: includeVal),
            URLQueryItem(name: "fields", value: fieldsVal)
        ]
        guard let url = components?.url,
              let data = await getData(url: url, language: language),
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
        let uniqueDevs = Array(NSOrderedSet(array: developers)) as? [String] ?? developers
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
            $0.lang.lowercased() == olang && $0.titleKind == "official" && $0.isMachine != true && nonEmpty($0.title) != nil
        })?.title {
            return official.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return nonEmpty(work.displayName) ?? work.id
    }

    private static func resolveChineseTitle(_ work: NextmoeWorkDTO, language: PreferredMetadataLanguage) -> String? {
        let keys = language == .zhHant ? ["zh-Hant", "zh-Hans"] : ["zh-Hans", "zh-Hant"]
        for key in keys {
            if let val = nonEmpty(work.localized?[key]?.value) { return val }
        }
        return work.titles?.first(where: { $0.lang.lowercased().hasPrefix("zh") }).flatMap { nonEmpty($0.title) }
    }

    private static func resolvePreferredTitle(
        _ work: NextmoeWorkDTO,
        language: PreferredMetadataLanguage,
        fallback: String
    ) -> String {
        for prefix in language.introLanguagePrefixes {
            if let matched = work.localized?.first(where: { $0.key.lowercased() == prefix })?.value.value,
               let valid = nonEmpty(matched) {
                return valid
            }
            if let matchedTitle = work.titles?.first(where: { $0.lang.lowercased().hasPrefix(prefix) })?.title,
               let valid = nonEmpty(matchedTitle) {
                return valid
            }
        }
        return fallback
    }

    private static func resolvePreferredIntro(
        _ work: NextmoeWorkDTO,
        language: PreferredMetadataLanguage
    ) -> String? {
        let intros = (work.intros ?? []).filter { nonEmpty($0.value) != nil }
        guard !intros.isEmpty else { return nil }

        // 第一轮优先非机翻，第二轮允许同语种机翻，英文在 introLanguagePrefixes 末尾作为兜底
        for preferNonMachine in [true, false] {
            for prefix in language.introLanguagePrefixes {
                if let hit = intros.first(where: {
                    $0.lang.lowercased().hasPrefix(prefix) && (!preferNonMachine || $0.isMachine != true)
                }) {
                    return GameMetadataExtractor.cleanMarkup(hit.value)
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
            .filter { $0.range(of: "^\\d{4}-\\d{2}-\\d{2}$", options: .regularExpression) != nil }
            .sorted()
        return dates.first
    }

    private static func extractRefs(_ work: NextmoeWorkDTO) -> (vndbId: String?, bgmId: String?) {
        var vndbIds = Set<String>()
        var bgmIds = Set<String>()
        for ref in work.refs ?? [] {
            let val = ref.externalId.trimmingCharacters(in: .whitespacesAndNewlines)
            if ref.source == "vndb", val.range(of: "^v\\d+$", options: [.regularExpression, .caseInsensitive]) != nil {
                vndbIds.insert(val.lowercased())
            } else if ref.source == "bangumi", val.range(of: "^\\d+$", options: .regularExpression) != nil {
                bgmIds.insert(val)
            }
        }
        return (vndbIds.count == 1 ? vndbIds.first : nil, bgmIds.count == 1 ? bgmIds.first : nil)
    }

    private static func collectAllTitles(_ work: NextmoeWorkDTO) -> [String] {
        var titles: [String] = []
        if let dn = nonEmpty(work.displayName) { titles.append(dn) }
        if let latin = nonEmpty(work.latin) { titles.append(latin) }
        for item in work.localized?.values ?? Dictionary<String, NextmoeLocalizedTextDTO>().values {
            if let val = nonEmpty(item.value) { titles.append(val) }
        }
        for item in work.titles ?? [] {
            if let t = nonEmpty(item.title) { titles.append(t) }
            if let l = nonEmpty(item.latin) { titles.append(l) }
        }
        return Array(Set(titles))
    }

    private static func isGameWork(_ work: NextmoeWorkDTO) -> Bool {
        work.medium == "galgame" || work.medium == "doujin_game"
    }

    private static func getData(url: URL, language: PreferredMetadataLanguage) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 12
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(language.acceptLanguageHeader, forHTTPHeaderField: "Accept-Language")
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
private struct NextmoeLocalizedTextDTO: Decodable { let value: String; let isMachine: Bool?
    enum CodingKeys: String, CodingKey { case value; case isMachine = "is_machine" }
}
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
