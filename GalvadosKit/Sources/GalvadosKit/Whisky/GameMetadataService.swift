//
//  GameMetadataService.swift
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

/// 单个元数据源返回的搜索候选条目
public struct GameMetadataCandidate: Identifiable, Hashable, Sendable {
    public let id: String
    public let displayName: String
    public let metadata: GameMetadata
    public let aliases: [String]

    public init(id: String, displayName: String, metadata: GameMetadata, aliases: [String] = []) {
        self.id = id
        self.displayName = displayName
        self.metadata = metadata
        self.aliases = aliases
    }
}

/// 选择文件后自动识别的结果集合
public struct AutoRecognitionResult: Sendable {
    public let query: String
    public let bestMetadata: GameMetadata?
    public let bestDisplayName: String
    public let candidates: [GameMetadataCandidate]

    public init(
        query: String,
        bestMetadata: GameMetadata?,
        bestDisplayName: String,
        candidates: [GameMetadataCandidate]
    ) {
        self.query = query
        self.bestMetadata = bestMetadata
        self.bestDisplayName = bestDisplayName
        self.candidates = candidates
    }
}

/// 编排多源并发检索、模糊重排与系统语言本地化增强的主服务
public enum GameMetadataService {
    /// 按当前系统语言（简繁互备、英文兜底）并发检索多个公开数据源，并预补全候选语言信息
    public static func search(
        query: String,
        language: PreferredMetadataLanguage = .current(),
        steamAppId: String? = nil,
        dlsiteId: String? = nil
    ) async -> [GameMetadataCandidate] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty || steamAppId != nil || dlsiteId != nil else { return [] }

        async let steamExact: GameMetadataCandidate? = {
            guard let steamAppId else { return nil }
            return await GameMetadataSteamSource.fetchByAppId(steamAppId, language: language)
        }()
        async let dlsiteExact: GameMetadataCandidate? = {
            if let id = dlsiteId {
                return await GameMetadataSources.fetchDLsite(productId: id, language: language)
            }
            if let detected = GameMetadataExtractor.detectDlsiteId(in: trimmed) {
                return await GameMetadataSources.fetchDLsite(productId: detected, language: language)
            }
            return nil
        }()
        async let steamResults = trimmed.isEmpty
            ? [] : GameMetadataSteamSource.search(query: trimmed, language: language)
        async let vndbResults = trimmed.isEmpty
            ? [] : GameMetadataSources.searchVNDB(query: trimmed, language: language)
        async let nextmoeResults = trimmed.isEmpty
            ? [] : GameMetadataNextmoeSource.search(query: trimmed, language: language)
        async let bgmResults = (!trimmed.isEmpty && (language.isChinese || language.isJapanese))
            ? GameMetadataSources.searchBangumi(query: trimmed, language: language) : []
        async let ymgalResults = (!trimmed.isEmpty && language.isChinese)
            ? GameMetadataSources.searchYMGal(query: trimmed) : []

        let (steamById, dlsiteById, steamList, vndbList, nextmoeList, bgmList, ymgalList) =
            await (steamExact, dlsiteExact, steamResults, vndbResults, nextmoeResults, bgmResults, ymgalResults)

        var merged: [GameMetadataCandidate] = []
        var seenIds = Set<String>()
        let appendUnique: (GameMetadataCandidate) -> Void = { item in
            if seenIds.insert(item.id).inserted { merged.append(item) }
        }
        if let steamById { appendUnique(steamById) }
        if let dlsiteById { appendUnique(dlsiteById) }
        for item in steamList + bgmList + nextmoeList.map(\.candidate) + vndbList + ymgalList {
            appendUnique(item)
        }

        let ranked = rankCandidates(merged, against: trimmed.isEmpty ? [] : [trimmed])
        return preEnrichCandidatesInBatch(ranked, nextmoeWorks: nextmoeList, language: language)
    }

    /// 从可执行文件提取多维线索并渐进式模糊搜索，按系统语言优先合并结果
    public static func autoRecognize(fileURL: URL) async -> AutoRecognitionResult {
        let language = PreferredMetadataLanguage.current()
        let extracted = GameMetadataExtractor.extractQuery(from: fileURL)

        var allCandidates: [GameMetadataCandidate] = []
        var seenIds = Set<String>()
        var searchedQueries = Set<String>()
        var usedQuery = extracted.searchQuery

        if extracted.steamAppId != nil || extracted.dlsiteId != nil {
            searchedQueries.insert(GameMetadataExtractor.normalizeForMatch(extracted.searchQuery))
            let initial = await search(
                query: extracted.searchQuery,
                language: language,
                steamAppId: extracted.steamAppId,
                dlsiteId: extracted.dlsiteId
            )
            for item in initial where seenIds.insert(item.id).inserted { allCandidates.append(item) }
        }

        for query in extracted.queries.prefix(3) where allCandidates.isEmpty ||
            bestScore(for: allCandidates, queries: extracted.queries) < 0.72 {
            let normalized = GameMetadataExtractor.normalizeForMatch(query)
            guard searchedQueries.insert(normalized).inserted else { continue }
            usedQuery = query
            let found = await search(query: query, language: language)
            for item in found where seenIds.insert(item.id).inserted { allCandidates.append(item) }
        }

        let ranked = rankCandidates(
            allCandidates,
            against: extracted.queries,
            pinnedAppId: extracted.steamAppId,
            pinnedDlsiteId: extracted.dlsiteId
        )

        guard let bestAnchor = ranked.first else {
            return AutoRecognitionResult(
                query: usedQuery,
                bestMetadata: nil,
                bestDisplayName: extracted.fallbackName,
                candidates: []
            )
        }

        let merged = mergeMatchingCandidates(anchor: bestAnchor, candidates: ranked, language: language)
        let displayName = nonEmpty(merged.localizedName)
            ?? nonEmpty(merged.originalName)
            ?? extracted.fallbackName

        return AutoRecognitionResult(
            query: usedQuery,
            bestMetadata: merged,
            bestDisplayName: displayName,
            candidates: ranked
        )
    }

    /// 点选单个候选（如 VNDB 英文候选）时，跨源关联补全当前系统语言对应的简介、标题与标签
    public static func enrichCandidate(
        _ candidate: GameMetadataCandidate,
        language: PreferredMetadataLanguage = .current()
    ) async -> GameMetadataCandidate {
        guard needsLocalizationEnrichment(candidate.metadata, language: language) else {
            return candidate
        }

        let queries = uniqueNonEmpty([
            candidate.metadata.localizedName,
            candidate.metadata.chineseName,
            candidate.metadata.originalName,
            candidate.displayName
        ])
        guard !queries.isEmpty else { return candidate }

        let vndbId = candidate.metadata.source == .vndb ? candidate.metadata.externalId : nil
        async let nextmoeHit = GameMetadataNextmoeSource.findMatchingWork(
            forVndbId: vndbId, queries: queries, language: language
        )
        async let bgmSearchHits: [GameMetadataCandidate] = (language.isChinese || language.isJapanese)
            ? GameMetadataSources.searchBangumi(query: queries[0], language: language, limit: 6) : []
        async let steamHits = GameMetadataSteamSource.search(query: queries[0], language: language, limit: 4)
        async let ymgalHits: [GameMetadataCandidate] = language.isChinese
            ? GameMetadataSources.searchYMGal(query: queries[0], limit: 4) : []

        let (resolvedNextmoe, bgmList, steamList, ymgalList) =
            await (nextmoeHit, bgmSearchHits, steamHits, ymgalHits)

        var pool: [GameMetadataCandidate] = [candidate]
        var verifiedIDs: Set<String> = []
        if let resolvedNextmoe {
            pool.append(resolvedNextmoe.candidate)
            verifiedIDs.insert(resolvedNextmoe.candidate.id)
            if let bgmId = resolvedNextmoe.bgmId, (language.isChinese || language.isJapanese),
               let exactBgm = await GameMetadataSources.fetchBangumiById(bgmId, language: language) {
                pool.append(exactBgm)
                verifiedIDs.insert(exactBgm.id)
            }
        }
        pool.append(contentsOf: bgmList + steamList + ymgalList)

        let merged = mergeMatchingCandidates(
            anchor: candidate,
            candidates: pool,
            language: language,
            verifiedSameWorkIDs: verifiedIDs
        )
        let bestDisplay = nonEmpty(merged.localizedName) ?? candidate.displayName
        return GameMetadataCandidate(
            id: candidate.id,
            displayName: bestDisplay,
            metadata: merged,
            aliases: candidate.aliases
        )
    }

    // MARK: - 模糊排序与同作品合并

    private static func needsLocalizationEnrichment(
        _ metadata: GameMetadata,
        language: PreferredMetadataLanguage
    ) -> Bool {
        if language == .en { return false }
        let summary = nonEmpty(metadata.summary)
        if metadata.source == .vndb {
            return true
        }
        guard let summary else { return true }
        if (language.isChinese || language.isJapanese), !GameMetadataExtractor.containsCJK(summary) {
            return true
        }
        return false
    }

    private static func preEnrichCandidatesInBatch(
        _ candidates: [GameMetadataCandidate],
        nextmoeWorks: [NextmoeResolvedWork],
        language: PreferredMetadataLanguage
    ) -> [GameMetadataCandidate] {
        guard language != .en else { return candidates }
        let nextmoeByVndb = Dictionary(
            nextmoeWorks.compactMap { work -> (String, GameMetadataCandidate)? in
                guard let vndbId = work.vndbId else { return nil }
                return (vndbId, work.candidate)
            },
            uniquingKeysWith: { first, _ in first }
        )

        return candidates.map { candidate in
            guard candidate.metadata.source == .vndb else { return candidate }
            var matchedPool: [GameMetadataCandidate] = [candidate]
            var verifiedIDs: Set<String> = []
            if let vndbId = candidate.metadata.externalId?.lowercased(), let refKun = nextmoeByVndb[vndbId] {
                matchedPool.append(refKun)
                verifiedIDs.insert(refKun.id)
            }
            for other in candidates where other.id != candidate.id && other.metadata.source != .vndb {
                if isSameGame(candidate, other) { matchedPool.append(other) }
            }
            guard matchedPool.count > 1 else { return candidate }
            let merged = mergeMatchingCandidates(
                anchor: candidate,
                candidates: matchedPool,
                language: language,
                verifiedSameWorkIDs: verifiedIDs
            )
            return GameMetadataCandidate(
                id: candidate.id,
                displayName: nonEmpty(merged.localizedName) ?? candidate.displayName,
                metadata: merged,
                aliases: candidate.aliases
            )
        }
    }

    private static func rankCandidates(
        _ candidates: [GameMetadataCandidate],
        against queries: [String],
        pinnedAppId: String? = nil,
        pinnedDlsiteId: String? = nil
    ) -> [GameMetadataCandidate] {
        // 先算分再排序，避免排序比较器内部重复执行 O(N log N) 次模糊字符串匹配
        candidates
            .map { candidate in
                (
                    candidate: candidate,
                    score: candidateRankScore(
                        candidate,
                        queries: queries,
                        pinnedAppId: pinnedAppId,
                        pinnedDlsiteId: pinnedDlsiteId
                    )
                )
            }
            .sorted { $0.score > $1.score }
            .map(\.candidate)
    }

    private static func candidateRankScore(
        _ candidate: GameMetadataCandidate,
        queries: [String],
        pinnedAppId: String? = nil,
        pinnedDlsiteId: String? = nil
    ) -> Double {
        if let pinnedAppId, candidate.metadata.source == .steam, candidate.metadata.externalId == pinnedAppId {
            return 2.0
        }
        if let pinnedDlsiteId, candidate.metadata.source == .dlsite, candidate.metadata.externalId == pinnedDlsiteId {
            return 2.0
        }
        let sim = similarityToQueries(candidate, queries: queries)
        let completenessBonus = (candidate.metadata.summary != nil ? 0.03 : 0.0)
            + (candidate.metadata.coverURL != nil ? 0.02 : 0.0)
        return sim + completenessBonus
    }

    private static func bestScore(for candidates: [GameMetadataCandidate], queries: [String]) -> Double {
        candidates.map { similarityToQueries($0, queries: queries) }.max() ?? 0.0
    }

    private static func similarityToQueries(_ candidate: GameMetadataCandidate, queries: [String]) -> Double {
        guard !queries.isEmpty else { return 0.5 }
        let titles = candidateTitles(candidate)
        var best = 0.0
        for query in queries {
            for title in titles {
                best = max(best, GameMetadataExtractor.fuzzySimilarity(query, title))
            }
        }
        return best
    }

    private static func candidateTitles(_ candidate: GameMetadataCandidate) -> [String] {
        let base = [
            candidate.displayName,
            candidate.metadata.localizedName,
            candidate.metadata.originalName,
            candidate.metadata.chineseName
        ].compactMap { $0 }
        return base + candidate.aliases
    }

    /// 仅从同一作品（与锚点标题高度相似或外部 ID 精确关联）的候选中按系统语言优先补全缺失字段
    private static func mergeMatchingCandidates(
        anchor: GameMetadataCandidate,
        candidates: [GameMetadataCandidate],
        language: PreferredMetadataLanguage,
        verifiedSameWorkIDs: Set<String> = []
    ) -> GameMetadata {
        let sameWork = candidates.filter { candidate in
            candidate.id == anchor.id
                || verifiedSameWorkIDs.contains(candidate.id)
                || isSameGame(anchor, candidate)
        }
        let orderedSources = orderedSources(for: language)
        let prioritized = orderedSources.compactMap { source in
            sameWork.first(where: { $0.metadata.source == source })?.metadata
        }
        let metas = prioritized.isEmpty ? [anchor.metadata] : prioritized

        let localizedName = firstNonEmpty(metas.map(\.localizedName)) ?? anchor.displayName
        let chineseName = firstNonEmpty(metas.map(\.chineseName))
        let originalName = firstNonEmpty(metas.map(\.originalName)) ?? localizedName
        let developer = firstNonEmpty(metas.map(\.developer))
        let releaseDate = firstNonEmpty(metas.map(\.releaseDate))
        let summary = selectBestSummary(from: metas, language: language)
        let coverURL = firstCoverURL(from: sameWork, language: language)
        let score = metas.compactMap(\.score).first(where: { $0 > 0 })
        let tags = mergeUniqueTags(from: metas, language: language)

        return GameMetadata(
            originalName: originalName,
            chineseName: chineseName,
            localizedName: localizedName,
            developer: developer,
            releaseDate: releaseDate,
            score: score,
            summary: summary,
            tags: tags,
            coverURL: coverURL,
            source: anchor.metadata.source,
            externalId: anchor.metadata.externalId
        )
    }

    private static func selectBestSummary(
        from metas: [GameMetadata],
        language: PreferredMetadataLanguage
    ) -> String? {
        if language.isChinese || language.isJapanese {
            if let cjkSummary = metas.compactMap({ nonEmpty($0.summary) })
                .first(where: { GameMetadataExtractor.containsCJK($0) }) {
                return cjkSummary
            }
        }
        return firstNonEmpty(metas.map(\.summary))
    }

    private static func isSameGame(_ anchor: GameMetadataCandidate, _ other: GameMetadataCandidate) -> Bool {
        let titlesA = candidateTitles(anchor)
        let titlesB = candidateTitles(other)
        for titleA in titlesA {
            for titleB in titlesB where GameMetadataExtractor.fuzzySimilarity(titleA, titleB) >= 0.65 {
                return true
            }
        }
        return false
    }

    private static func orderedSources(for language: PreferredMetadataLanguage) -> [MetadataSource] {
        switch language {
        case .zhHans, .zhHant:
            return [.dlsite, .kun, .bgm, .steam, .ymgal, .vndb]
        case .ja:
            return [.dlsite, .steam, .kun, .vndb, .bgm]
        default:
            return [.steam, .kun, .vndb, .dlsite]
        }
    }

    private static func firstCoverURL(
        from candidates: [GameMetadataCandidate],
        language: PreferredMetadataLanguage
    ) -> String? {
        // 竖版海报源优先，避免横图裁切
        let coverOrder: [MetadataSource] = language.isChinese
            ? [.vndb, .kun, .bgm, .steam, .dlsite, .ymgal]
            : [.steam, .vndb, .kun, .dlsite, .bgm]
        for source in coverOrder {
            if let url = candidates.first(where: { $0.metadata.source == source })?.metadata.coverURL {
                return url
            }
        }
        return candidates.compactMap(\.metadata.coverURL).first
    }

    private static func mergeUniqueTags(
        from sources: [GameMetadata],
        language: PreferredMetadataLanguage
    ) -> [String] {
        let sorted = (language.isChinese || language.isJapanese)
            ? sources.sorted { ($0.source != .vndb) && ($1.source == .vndb) }
            : sources
        var seen = Set<String>()
        var result: [String] = []
        for meta in sorted {
            for tag in meta.tags where seen.insert(tag.lowercased()).inserted {
                result.append(tag)
            }
        }
        return Array(result.prefix(24))
    }

    private static func uniqueNonEmpty(_ values: [String?]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for value in values {
            if let valid = nonEmpty(value), seen.insert(valid.lowercased()).inserted {
                result.append(valid)
            }
        }
        return result
    }

    private static func firstNonEmpty(_ values: [String?]) -> String? {
        for value in values {
            if let valid = nonEmpty(value) { return valid }
        }
        return nil
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
