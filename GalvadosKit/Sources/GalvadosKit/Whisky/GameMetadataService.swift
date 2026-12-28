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
import os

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
    enum SourceBatch: Sendable {
        case candidates([GameMetadataCandidate])
        case nextmoe([NextmoeResolvedWork])
    }

    private struct SearchCacheKey: Hashable, Sendable {
        let query: String
        let languageCode: String
        let steamAppId: String?
        let dlsiteId: String?
    }

    private struct EnrichCacheKey: Hashable, Sendable {
        let candidateId: String
        let languageCode: String
    }

    private struct CacheEntry<Value: Sendable>: Sendable {
        let value: Value
        let expiresAt: Date
        let insertedAt: Date
    }

    private static let cacheTTL: TimeInterval = 300
    private static let maxCacheEntries = 64
    private static let searchCache = OSAllocatedUnfairLock<[SearchCacheKey: CacheEntry<[GameMetadataCandidate]>]>(
        initialState: [:]
    )
    private static let enrichCache = OSAllocatedUnfairLock<[EnrichCacheKey: CacheEntry<GameMetadataCandidate>]>(
        initialState: [:]
    )

    static func clearCachesForTesting() {
        searchCache.withLock { $0.removeAll() }
        enrichCache.withLock { $0.removeAll() }
    }

    private static func getCached<Key: Hashable & Sendable, Value: Sendable>(
        for key: Key,
        in cache: OSAllocatedUnfairLock<[Key: CacheEntry<Value>]>
    ) -> Value? {
        cache.withLock { storage in
            guard let entry = storage[key] else { return nil }
            guard entry.expiresAt > Date.now else {
                storage.removeValue(forKey: key)
                return nil
            }
            return entry.value
        }
    }

    private static func setCached<Key: Hashable & Sendable, Value: Sendable>(
        _ value: Value,
        for key: Key,
        in cache: OSAllocatedUnfairLock<[Key: CacheEntry<Value>]>
    ) {
        let now = Date.now
        let entry = CacheEntry(value: value, expiresAt: now.addingTimeInterval(cacheTTL), insertedAt: now)
        cache.withLock { storage in
            storage = storage.filter { $0.value.expiresAt > now }
            if storage.count >= maxCacheEntries, storage[key] == nil,
               let oldestKey = storage.min(by: { $0.value.insertedAt < $1.value.insertedAt })?.key {
                storage.removeValue(forKey: oldestKey)
            }
            storage[key] = entry
        }
    }

    /// 按当前系统语言（简繁互备、英文兜底）并发流式检索多个公开数据源，快源先行回调并受软超时保护
    public static func searchStream(
        query: String,
        language: PreferredMetadataLanguage = .current(),
        steamAppId: String? = nil,
        dlsiteId: String? = nil
    ) -> AsyncStream<[GameMetadataCandidate]> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        var sourceTasks: [@Sendable () async -> SourceBatch] = []

        if let steamAppId {
            sourceTasks.append {
                if let hit = await GameMetadataSteamSource.fetchByAppId(steamAppId, language: language) {
                    return .candidates([hit])
                }
                return .candidates([])
            }
        }
        if let id = dlsiteId ?? (trimmed.isEmpty ? nil : GameMetadataExtractor.detectDlsiteId(in: trimmed)) {
            sourceTasks.append {
                if let hit = await GameMetadataSources.fetchDLsite(productId: id, language: language) {
                    return .candidates([hit])
                }
                return .candidates([])
            }
        }
        if !trimmed.isEmpty {
            sourceTasks.append {
                .candidates(await GameMetadataSteamSource.search(query: trimmed, language: language))
            }
            sourceTasks.append {
                .candidates(await GameMetadataSources.searchVNDB(query: trimmed, language: language))
            }
            sourceTasks.append {
                .nextmoe(await GameMetadataNextmoeSource.search(query: trimmed, language: language))
            }
            if language.isChinese || language.isJapanese {
                sourceTasks.append {
                    .candidates(await GameMetadataSources.searchBangumi(query: trimmed, language: language))
                }
            }
            if language.isChinese {
                sourceTasks.append {
                    .candidates(await GameMetadataSources.searchYMGal(query: trimmed))
                }
            }
        }

        return searchStream(
            query: trimmed,
            language: language,
            steamAppId: steamAppId,
            dlsiteId: dlsiteId,
            deadline: .seconds(5),
            useCache: true,
            sourceTasks: sourceTasks
        )
    }

    static func searchStream(
        query: String,
        language: PreferredMetadataLanguage = .current(),
        steamAppId: String? = nil,
        dlsiteId: String? = nil,
        deadline: Duration = .seconds(5),
        useCache: Bool = true,
        sourceTasks: [@Sendable () async -> SourceBatch]
    ) -> AsyncStream<[GameMetadataCandidate]> {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let cacheKey = SearchCacheKey(
            query: GameMetadataExtractor.normalizeForMatch(trimmed),
            languageCode: language.isoLanguageCode,
            steamAppId: steamAppId,
            dlsiteId: dlsiteId
        )

        return AsyncStream { continuation in
            guard !trimmed.isEmpty || steamAppId != nil || dlsiteId != nil else {
                continuation.finish()
                return
            }

            if useCache, let cached = getCached(for: cacheKey, in: searchCache) {
                continuation.yield(cached)
                continuation.finish()
                return
            }

            let queries = trimmed.isEmpty ? [] : [trimmed]
            let producerTask = Task {
                enum GroupEvent: Sendable {
                    case batch(SourceBatch)
                    case deadline
                }

                var merged: [GameMetadataCandidate] = []
                var seenIds = Set<String>()
                var nextmoeWorks: [NextmoeResolvedWork] = []
                var seenNextmoeIds = Set<String>()
                var lastEmitted: [GameMetadataCandidate]?
                var didYield = false
                var timedOut = false
                var remainingSources = sourceTasks.count

                if remainingSources > 0 {
                    await withTaskGroup(of: GroupEvent?.self) { group in
                        group.addTask {
                            do {
                                try await Task.sleep(for: deadline)
                                return .deadline
                            } catch {
                                return nil
                            }
                        }

                        for sourceTask in sourceTasks {
                            group.addTask {
                                guard !Task.isCancelled else { return nil }
                                return .batch(await sourceTask())
                            }
                        }

                        for await event in group {
                            guard let event else { continue }
                            if Task.isCancelled {
                                group.cancelAll()
                                break
                            }
                            switch event {
                            case .deadline:
                                timedOut = true
                                group.cancelAll()
                            case let .batch(batch):
                                remainingSources -= 1
                                var updated = false
                                switch batch {
                                case let .candidates(items):
                                    for item in items where seenIds.insert(item.id).inserted {
                                        merged.append(item)
                                        updated = true
                                    }
                                case let .nextmoe(works):
                                    for work in works {
                                        if seenNextmoeIds.insert(work.candidate.id).inserted {
                                            nextmoeWorks.append(work)
                                            updated = true
                                        }
                                        if seenIds.insert(work.candidate.id).inserted {
                                            merged.append(work.candidate)
                                            updated = true
                                        }
                                    }
                                }
                                if updated {
                                    let ranked = rankCandidates(merged, against: queries)
                                    let enriched = preEnrichCandidatesInBatch(
                                        ranked,
                                        nextmoeWorks: nextmoeWorks,
                                        language: language
                                    )
                                    lastEmitted = enriched
                                    didYield = true
                                    continuation.yield(enriched)
                                }
                                if remainingSources <= 0 {
                                    group.cancelAll()
                                }
                            }
                            if timedOut || remainingSources <= 0 {
                                break
                            }
                        }
                    }
                }

                if !Task.isCancelled {
                    if !didYield {
                        continuation.yield([])
                    }
                    if !timedOut, useCache, let finalResult = lastEmitted, !finalResult.isEmpty {
                        setCached(finalResult, for: cacheKey, in: searchCache)
                    }
                }
                continuation.finish()
            }

            continuation.onTermination = { _ in
                producerTask.cancel()
            }
        }
    }

    /// 按当前系统语言（简繁互备、英文兜底）并发检索多个公开数据源，并预补全候选语言信息
    public static func search(
        query: String,
        language: PreferredMetadataLanguage = .current(),
        steamAppId: String? = nil,
        dlsiteId: String? = nil
    ) async -> [GameMetadataCandidate] {
        var latest: [GameMetadataCandidate] = []
        for await batch in searchStream(
            query: query,
            language: language,
            steamAppId: steamAppId,
            dlsiteId: dlsiteId
        ) {
            latest = batch
        }
        return latest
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

        for query in extracted.queries.prefix(2) {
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

        let cacheKey = EnrichCacheKey(candidateId: candidate.id, languageCode: language.isoLanguageCode)
        if let cached = getCached(for: cacheKey, in: enrichCache) {
            return cached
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
        let ymgalExactGid: Int? = (candidate.metadata.source == .ymgal && candidate.metadata.summary == nil)
            ? candidate.metadata.externalId.flatMap(Int.init)
            : nil
        guard !queries.isEmpty || steamExactAppId != nil || ymgalExactGid != nil else { return candidate }

        let vndbId = candidate.metadata.source == .vndb ? candidate.metadata.externalId : nil
        var effectiveAnchor = candidate
        var pool: [GameMetadataCandidate] = [candidate]
        var verifiedIDs: Set<String> = []
        let result: GameMetadataCandidate

        if language.isChinese || language.isJapanese {
            async let steamExactTask: GameMetadataCandidate? = {
                guard shouldFetchSteamDetails, let steamExactAppId else { return nil }
                return await GameMetadataSteamSource.fetchByAppId(steamExactAppId, language: language)
            }()
            async let ymgalDetailTask: (summary: String?, coverURL: String?)? = {
                guard let ymgalExactGid else { return nil }
                return await GameMetadataSources.fetchYMGalDetail(gid: ymgalExactGid)
            }()
            async let nextmoeHit = queries.isEmpty ? nil : GameMetadataNextmoeSource.findMatchingWork(
                forVndbId: vndbId, queries: queries, language: language
            )
            async let bgmSearchHits: [GameMetadataCandidate] = queries.isEmpty
                ? [] : GameMetadataSources.searchBangumi(query: queries[0], language: language, limit: 6)
            async let ymgalHits: [GameMetadataCandidate] = (
                ymgalExactGid == nil && !queries.isEmpty && language.isChinese
            ) ? GameMetadataSources.searchYMGal(query: queries[0], limit: 4) : []

            let (steamExact, ymgalDetail, resolvedNextmoe, bgmList, ymgalList) =
                await (steamExactTask, ymgalDetailTask, nextmoeHit, bgmSearchHits, ymgalHits)

            if let steamExact {
                if steamExact.id == candidate.id {
                    pool[0] = steamExact
                    effectiveAnchor = steamExact
                } else {
                    pool.append(steamExact)
                }
                verifiedIDs.insert(steamExact.id)
            }
            if let ymgalDetail {
                var updatedMeta = candidate.metadata
                if let summary = ymgalDetail.summary { updatedMeta.summary = summary }
                if let coverURL = ymgalDetail.coverURL { updatedMeta.coverURL = coverURL }
                let updatedCandidate = GameMetadataCandidate(
                    id: candidate.id,
                    displayName: candidate.displayName,
                    metadata: updatedMeta,
                    aliases: candidate.aliases
                )
                pool[0] = updatedCandidate
                effectiveAnchor = updatedCandidate
                verifiedIDs.insert(updatedCandidate.id)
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
                anchor: effectiveAnchor,
                candidates: pool,
                language: language,
                verifiedSameWorkIDs: verifiedIDs
            )
            if needsLocalizationEnrichment(merged, language: language) {
                let ymgalFallbackCandidate: GameMetadataCandidate? = (ymgalExactGid == nil && language.isChinese)
                    ? ymgalList.first { item in
                        item.metadata.summary == nil
                            && item.metadata.externalId.flatMap(Int.init) != nil
                            && isSameGame(effectiveAnchor, item)
                    }
                    : nil
                async let steamFallbackTask: [GameMetadataCandidate] = {
                    guard steamExactAppId == nil, let primaryQuery = queries.first else { return [] }
                    return await GameMetadataSteamSource.search(
                        query: primaryQuery,
                        language: language,
                        limit: 1,
                        fetchDetails: true
                    )
                }()
                async let ymgalFallbackDetailTask: (summary: String?, coverURL: String?)? = {
                    guard let gid = ymgalFallbackCandidate?.metadata.externalId.flatMap(Int.init) else {
                        return nil
                    }
                    return await GameMetadataSources.fetchYMGalDetail(gid: gid)
                }()

                let (steamFallback, ymgalFallbackDetail) = await (steamFallbackTask, ymgalFallbackDetailTask)
                var addedFallback = false
                if !steamFallback.isEmpty {
                    pool.append(contentsOf: steamFallback)
                    addedFallback = true
                }
                if let baseYmgal = ymgalFallbackCandidate, let detail = ymgalFallbackDetail {
                    var updatedMeta = baseYmgal.metadata
                    if let summary = detail.summary { updatedMeta.summary = summary }
                    if let coverURL = detail.coverURL { updatedMeta.coverURL = coverURL }
                    let enrichedYmgal = GameMetadataCandidate(
                        id: baseYmgal.id,
                        displayName: baseYmgal.displayName,
                        metadata: updatedMeta,
                        aliases: baseYmgal.aliases
                    )
                    pool.append(enrichedYmgal)
                    verifiedIDs.insert(enrichedYmgal.id)
                    addedFallback = true
                }
                if addedFallback {
                    merged = mergeMatchingCandidates(
                        anchor: effectiveAnchor,
                        candidates: pool,
                        language: language,
                        verifiedSameWorkIDs: verifiedIDs
                    )
                }
            }
            result = buildEnrichedCandidate(from: merged, base: effectiveAnchor)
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
                return await GameMetadataSteamSource.search(
                    query: primaryQuery,
                    language: language,
                    limit: 1,
                    fetchDetails: true
                )
            }()

            let (resolvedNextmoe, steamList) = await (nextmoeHit, steamTask)
            if let resolvedNextmoe {
                pool.append(resolvedNextmoe.candidate)
                verifiedIDs.insert(resolvedNextmoe.candidate.id)
            }
            if steamExactAppId != nil, let exactSteam = steamList.first {
                if exactSteam.id == candidate.id {
                    pool[0] = exactSteam
                    effectiveAnchor = exactSteam
                }
                verifiedIDs.insert(exactSteam.id)
            }
            pool.append(contentsOf: steamList)

            let merged = mergeMatchingCandidates(
                anchor: effectiveAnchor,
                candidates: pool,
                language: language,
                verifiedSameWorkIDs: verifiedIDs
            )
            result = buildEnrichedCandidate(from: merged, base: effectiveAnchor)
        }

        if !Task.isCancelled {
            setCached(result, for: cacheKey, in: enrichCache)
        }
        return result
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
            let needsKunMetadataFill = candidate.metadata.source == .kun && (
                candidate.metadata.releaseDate == nil
                    || candidate.metadata.score == nil
                    || candidate.metadata.tags.isEmpty
            )
            guard needsEnrichment[idx] || needsKunMetadataFill else {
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
            let allowVndbMetadataDonor = !needsEnrichment[idx] && needsKunMetadataFill
            for (otherIdx, other) in candidates.enumerated() where other.id != candidate.id
                && (allowVndbMetadataDonor || !needsEnrichment[otherIdx] || other.metadata.source != .vndb) {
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
    static func mergeMatchingCandidates(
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
        let prioritized = orderedSources.flatMap { source in
            sameWork
                .filter { $0.metadata.source == source }
                .sorted { lhs, rhs in
                    let lhsHasSummary = lhs.metadata.summary.trimmedNonEmpty != nil
                    let rhsHasSummary = rhs.metadata.summary.trimmedNonEmpty != nil
                    if lhsHasSummary != rhsHasSummary { return lhsHasSummary }
                    let lhsVerified = verifiedSameWorkIDs.contains(lhs.id)
                    let rhsVerified = verifiedSameWorkIDs.contains(rhs.id)
                    if lhsVerified != rhsVerified { return lhsVerified }
                    return false
                }
                .map(\.metadata)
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
        if language != .en, let englishFallback = summaries.first(where: {
            GameMetadataExtractor.matchesPreferredLanguage($0, language: .en)
        }) {
            return englishFallback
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
            return [.dlsite, .bgm, .steam, .ymgal, .kun, .vndb]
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
