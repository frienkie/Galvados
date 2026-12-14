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
        await autoRecognize(extracted: GameMetadataExtractor.extractQuery(from: fileURL))
    }

    /// 基于预先提取的游戏线索执行多源渐进搜索与自动识别，避免重复解析可执行文件
    public static func autoRecognize(extracted: ExtractedGameQuery) async -> AutoRecognitionResult {
        let language = PreferredMetadataLanguage.current()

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

        for query in extracted.queries.prefix(3) {
            let hasExactPinHit = (extracted.steamAppId.map { appId in
                allCandidates.contains { $0.metadata.source == .steam && $0.metadata.externalId == appId }
            } ?? false) || (extracted.dlsiteId.map { dlId in
                allCandidates.contains { $0.metadata.source == .dlsite && $0.metadata.externalId == dlId }
            } ?? false)
            if hasExactPinHit { break }
            guard allCandidates.isEmpty || bestScore(for: allCandidates, queries: extracted.queries) < 0.72 else {
                break
            }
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

        let initialMerged = mergeMatchingCandidates(anchor: bestAnchor, candidates: ranked, language: language)
        var merged = initialMerged
        if needsLocalizationEnrichment(initialMerged, language: language) {
            let anchorName = initialMerged.localizedName.trimmedNonEmpty ?? bestAnchor.displayName
            let anchorCandidate = GameMetadataCandidate(
                id: bestAnchor.id,
                displayName: anchorName,
                metadata: initialMerged,
                aliases: bestAnchor.aliases
            )
            let enriched = await enrichCandidate(anchorCandidate, language: language)
            merged = enriched.metadata
        }

        let displayName = merged.localizedName.trimmedNonEmpty
            ?? merged.originalName.trimmedNonEmpty
            ?? extracted.fallbackName

        return AutoRecognitionResult(
            query: usedQuery,
            bestMetadata: merged,
            bestDisplayName: displayName,
            candidates: ranked
        )
    }

    /// 点选单个候选（如 VNDB 英文候选或缺失简介条目）时，跨源关联补全当前系统语言对应的简介、标题与标签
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
        let steamExactAppId = candidate.metadata.source == .steam ? candidate.metadata.externalId.trimmedNonEmpty : nil
        // 若 Steam 搜索列表已拉取过完整详情（非极简占位项），不再重复请求相同 AppID
        let shouldFetchSteamDetails = steamExactAppId != nil
            && candidate.aliases.isEmpty
            && candidate.metadata.developer == nil
            && candidate.metadata.releaseDate == nil
        guard !queries.isEmpty || steamExactAppId != nil else { return candidate }

        let vndbId = candidate.metadata.source == .vndb ? candidate.metadata.externalId : nil
        var pool: [GameMetadataCandidate] = [candidate]
        var verifiedIDs: Set<String> = []

        if language.isChinese || language.isJapanese {
            async let steamExactTask: GameMetadataCandidate? = {
                guard shouldFetchSteamDetails, let steamExactAppId else { return nil }
                return await GameMetadataSteamSource.fetchByAppId(steamExactAppId, language: language)
            }()
            async let nextmoeHit = queries.isEmpty ? nil : GameMetadataNextmoeSource.findMatchingWork(
                forVndbId: vndbId, queries: queries, language: language
            )
            async let bgmSearchHits: [GameMetadataCandidate] = queries.isEmpty
                ? [] : GameMetadataSources.searchBangumi(query: queries[0], language: language, limit: 6)
            async let ymgalHits: [GameMetadataCandidate] = (!queries.isEmpty && language.isChinese)
                ? GameMetadataSources.searchYMGal(query: queries[0], limit: 4) : []

            let (steamExact, resolvedNextmoe, bgmList, ymgalList) =
                await (steamExactTask, nextmoeHit, bgmSearchHits, ymgalHits)

            if let steamExact {
                pool.append(steamExact)
                verifiedIDs.insert(steamExact.id)
            }
            if let resolvedNextmoe {
                pool.append(resolvedNextmoe.candidate)
                verifiedIDs.insert(resolvedNextmoe.candidate.id)
                if let bgmId = resolvedNextmoe.bgmId,
                   !bgmList.contains(where: { $0.metadata.externalId == bgmId }),
                   let exactBgm = await GameMetadataSources.fetchBangumiById(bgmId, language: language) {
                    pool.append(exactBgm)
                    verifiedIDs.insert(exactBgm.id)
                }
            }
            pool.append(contentsOf: bgmList + ymgalList)

            var merged = mergeMatchingCandidates(
                anchor: candidate,
                candidates: pool,
                language: language,
                verifiedSameWorkIDs: verifiedIDs
            )
            if needsLocalizationEnrichment(merged, language: language),
               steamExactAppId == nil,
               let primaryQuery = queries.first {
                let steamFallback = await GameMetadataSteamSource.search(
                    query: primaryQuery, language: language, limit: 2
                )
                if !steamFallback.isEmpty {
                    pool.append(contentsOf: steamFallback)
                    merged = mergeMatchingCandidates(
                        anchor: candidate,
                        candidates: pool,
                        language: language,
                        verifiedSameWorkIDs: verifiedIDs
                    )
                }
            }
            return buildEnrichedCandidate(from: merged, base: candidate)
        } else {
            async let nextmoeHit = queries.isEmpty ? nil : GameMetadataNextmoeSource.findMatchingWork(
                forVndbId: vndbId, queries: queries, language: language
            )
            async let steamTask: [GameMetadataCandidate] = {
                if shouldFetchSteamDetails, let steamExactAppId,
                   let exact = await GameMetadataSteamSource.fetchByAppId(steamExactAppId, language: language) {
                    return [exact]
                }
                guard steamExactAppId == nil, let primaryQuery = queries.first else { return [] }
                return await GameMetadataSteamSource.search(query: primaryQuery, language: language, limit: 2)
            }()

            let (resolvedNextmoe, steamList) = await (nextmoeHit, steamTask)
            if let resolvedNextmoe {
                pool.append(resolvedNextmoe.candidate)
                verifiedIDs.insert(resolvedNextmoe.candidate.id)
            }
            if steamExactAppId != nil, let exactSteam = steamList.first {
                verifiedIDs.insert(exactSteam.id)
            }
            pool.append(contentsOf: steamList)

            let merged = mergeMatchingCandidates(
                anchor: candidate,
                candidates: pool,
                language: language,
                verifiedSameWorkIDs: verifiedIDs
            )
            return buildEnrichedCandidate(from: merged, base: candidate)
        }
    }

    private static func buildEnrichedCandidate(
        from merged: GameMetadata,
        base: GameMetadataCandidate
    ) -> GameMetadataCandidate {
        let bestDisplay = merged.localizedName.trimmedNonEmpty ?? base.displayName
        return GameMetadataCandidate(
            id: base.id,
            displayName: bestDisplay,
            metadata: merged,
            aliases: base.aliases
        )
    }

    // MARK: - 模糊排序与同作品合并

    /// 判断候选元数据是否仍缺少当前系统语言所需的本地化简介或非拉丁标题
    public static func needsLocalizationEnrichment(
        _ metadata: GameMetadata,
        language: PreferredMetadataLanguage = .current()
    ) -> Bool {
        guard let summary = metadata.summary.trimmedNonEmpty else { return true }
        if !GameMetadataExtractor.matchesPreferredLanguage(
            summary,
            language: language,
            allowChineseVariantFallback: true
        ) {
            return true
        }
        if metadata.source == .vndb, GameMetadataExtractor.titleRequiresNonLatinScript(for: language) {
            let titleCandidate = metadata.localizedName.trimmedNonEmpty ?? metadata.chineseName.trimmedNonEmpty
            guard let titleCandidate,
                  GameMetadataExtractor.matchesPreferredLanguage(
                      titleCandidate,
                      language: language,
                      allowChineseVariantFallback: true
                  ) else {
                return true
            }
        }
        return false
    }

    static func preEnrichCandidatesInBatch(
        _ candidates: [GameMetadataCandidate],
        nextmoeWorks: [NextmoeResolvedWork],
        language: PreferredMetadataLanguage
    ) -> [GameMetadataCandidate] {
        let nextmoeByVndb = Dictionary(
            nextmoeWorks.compactMap { work -> (String, GameMetadataCandidate)? in
                guard let vndbId = work.vndbId else { return nil }
                return (vndbId, work.candidate)
            },
            uniquingKeysWith: { first, _ in first }
        )
        // 预计算每个候选是否需要补全及提取去重标题，避免嵌套循环重复运行 NLLanguageRecognizer 与重复构造标题列表
        let needsEnrichment = candidates.map { needsLocalizationEnrichment($0.metadata, language: language) }
        let titlesByIndex = candidates.map(candidateTitles)

        return candidates.enumerated().map { idx, candidate in
            guard needsEnrichment[idx] else {
                return candidate
            }
            var matchedPool: [GameMetadataCandidate] = [candidate]
            var verifiedIDs: Set<String> = []
            if candidate.metadata.source == .vndb,
               let vndbId = candidate.metadata.externalId?.lowercased(),
               let refKun = nextmoeByVndb[vndbId] {
                matchedPool.append(refKun)
                verifiedIDs.insert(refKun.id)
            }
            let anchorTitles = titlesByIndex[idx]
            for (otherIdx, other) in candidates.enumerated() where other.id != candidate.id
                && (!needsEnrichment[otherIdx] || other.metadata.source != .vndb) {
                if hasMatchingTitle(anchorTitles, titlesByIndex[otherIdx]) {
                    matchedPool.append(other)
                    verifiedIDs.insert(other.id)
                }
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
                displayName: merged.localizedName.trimmedNonEmpty ?? candidate.displayName,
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
        var seen = Set<String>()
        var result: [String] = []
        let raw = [
            candidate.displayName,
            candidate.metadata.localizedName,
            candidate.metadata.originalName,
            candidate.metadata.chineseName
        ].compactMap { $0 } + candidate.aliases
        for item in raw {
            if let valid = item.trimmedNonEmpty, seen.insert(valid).inserted {
                result.append(valid)
            }
        }
        return result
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

        let localizedName = selectBestLocalizedName(from: metas, anchor: anchor, language: language)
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

    private static func selectBestLocalizedName(
        from metas: [GameMetadata],
        anchor: GameMetadataCandidate,
        language: PreferredMetadataLanguage
    ) -> String {
        let names = metas.compactMap { $0.localizedName.trimmedNonEmpty }
        if let strictMatch = names.first(where: {
            GameMetadataExtractor.matchesPreferredLanguage(
                $0,
                language: language,
                allowChineseVariantFallback: false
            )
        }) {
            return strictMatch
        }
        if language.isChinese, let fallbackMatch = names.first(where: {
            GameMetadataExtractor.matchesPreferredLanguage(
                $0,
                language: language,
                allowChineseVariantFallback: true
            )
        }) {
            return fallbackMatch
        }
        return firstNonEmpty(metas.map(\.localizedName)) ?? anchor.displayName
    }

    private static func selectBestSummary(
        from metas: [GameMetadata],
        language: PreferredMetadataLanguage
    ) -> String? {
        let summaries = metas.compactMap { $0.summary.trimmedNonEmpty }
        if let strictMatch = summaries.first(where: {
            GameMetadataExtractor.matchesPreferredLanguage(
                $0,
                language: language,
                allowChineseVariantFallback: false
            )
        }) {
            return strictMatch
        }
        if language.isChinese, let fallbackMatch = summaries.first(where: {
            GameMetadataExtractor.matchesPreferredLanguage(
                $0,
                language: language,
                allowChineseVariantFallback: true
            )
        }) {
            return fallbackMatch
        }
        return firstNonEmpty(metas.map(\.summary))
    }

    private static func hasMatchingTitle(_ titlesA: [String], _ titlesB: [String]) -> Bool {
        for titleA in titlesA {
            for titleB in titlesB where GameMetadataExtractor.fuzzySimilarity(titleA, titleB) >= 0.65 {
                return true
            }
        }
        return false
    }

    private static func isSameGame(_ anchor: GameMetadataCandidate, _ other: GameMetadataCandidate) -> Bool {
        hasMatchingTitle(candidateTitles(anchor), candidateTitles(other))
    }

    private static func orderedSources(for language: PreferredMetadataLanguage) -> [MetadataSource] {
        switch language {
        case .zhHans, .zhHant:
            return [.dlsite, .kun, .bgm, .steam, .ymgal, .vndb]
        case .ja:
            return [.dlsite, .kun, .steam, .bgm, .vndb]
        case .ko:
            return [.dlsite, .steam, .kun, .vndb]
        case .en, .other:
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
        let sorted = (language != .en)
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
            if let valid = value.trimmedNonEmpty, seen.insert(valid.lowercased()).inserted {
                result.append(valid)
            }
        }
        return result
    }

    private static func firstNonEmpty(_ values: [String?]) -> String? {
        for value in values {
            if let valid = value.trimmedNonEmpty { return valid }
        }
        return nil
    }
}
