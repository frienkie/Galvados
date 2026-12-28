import Foundation
import os
import Testing
@testable import GalvadosKit

@Suite(.serialized)
struct GameMetadataServiceTests {
    @Test func languageMatcherDistinguishesCJKScriptsAndVariants() {
        let simplified = "这是讲述少年在海边小镇度过最后一个夏天并寻找回忆的视觉小说故事。"
        let traditional = "這是講述少年在海邊小鎮度過最後一個夏天並尋找回憶的視覺小說故事。"
        let japanese = "これは海辺の町で過ごす最後の夏と記憶をめぐるビジュアルノベルです。"
        let korean = "이 작품은 바닷가 마을에서 마지막 여름을 보내며 기억을 찾는 비주얼 노벨입니다."

        #expect(GameMetadataExtractor.matchesPreferredLanguage(simplified, language: .zhHans, allowChineseVariantFallback: false))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(traditional, language: .zhHans, allowChineseVariantFallback: false))
        #expect(GameMetadataExtractor.matchesPreferredLanguage(traditional, language: .zhHans, allowChineseVariantFallback: true))

        #expect(GameMetadataExtractor.matchesPreferredLanguage(traditional, language: .zhHant, allowChineseVariantFallback: false))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(simplified, language: .zhHant, allowChineseVariantFallback: false))

        #expect(GameMetadataExtractor.matchesPreferredLanguage(japanese, language: .ja))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(simplified, language: .ja))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(japanese, language: .zhHans))

        #expect(GameMetadataExtractor.matchesPreferredLanguage(korean, language: .ko))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage("English visual novel", language: .ko))
    }

    @Test func languageMatcherHandlesEnglishAndEuropeanOrCyrillicLanguages() {
        let english = "A visual novel set in a quiet coastal town during the final summer before graduation."
        let french = "Un roman visuel se déroulant dans une paisible ville côtière durant le dernier été avant la fin des études."
        let german = "Eine Visual Novel über einen letzten Sommer in einer ruhigen Küstenstadt voller Geheimnisse."
        let russian = "Визуальная новелла о последнем лете в тихом прибрежном городке, полном воспоминаний."

        #expect(GameMetadataExtractor.matchesPreferredLanguage(english, language: .en))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(french, language: .en))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage("中文简介内容", language: .en))

        #expect(GameMetadataExtractor.matchesPreferredLanguage(french, language: .other("fr")))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(english, language: .other("fr")))

        #expect(GameMetadataExtractor.matchesPreferredLanguage(german, language: .other("de")))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(english, language: .other("de")))

        #expect(GameMetadataExtractor.matchesPreferredLanguage(russian, language: .other("ru")))
        #expect(!GameMetadataExtractor.matchesPreferredLanguage(english, language: .other("ru")))
    }

    @Test func needsLocalizationEnrichmentHandlesAllLanguagesWithoutRedundantRefetch() {
        let englishSummary = "A story about friendship and memories during summer vacation."
        let vndbEnglish = GameMetadata(
            originalName: "Summer Pockets",
            localizedName: "Summer Pockets",
            summary: englishSummary,
            source: .vndb,
            externalId: "v20424"
        )
        #expect(GameMetadataService.needsLocalizationEnrichment(vndbEnglish, language: .zhHans))
        #expect(GameMetadataService.needsLocalizationEnrichment(vndbEnglish, language: .ja))
        #expect(GameMetadataService.needsLocalizationEnrichment(vndbEnglish, language: .ko))
        #expect(GameMetadataService.needsLocalizationEnrichment(vndbEnglish, language: .other("fr")))
        #expect(!GameMetadataService.needsLocalizationEnrichment(vndbEnglish, language: .en))

        let vndbMergedZh = GameMetadata(
            originalName: "サマーポケッツ",
            chineseName: "夏日口袋",
            localizedName: "夏日口袋",
            summary: "为了整理祖母的遗物，主角独自前往鸟白岛度过最后的暑假。",
            source: .vndb,
            externalId: "v20424"
        )
        #expect(!GameMetadataService.needsLocalizationEnrichment(vndbMergedZh, language: .zhHans))

        let vndbFrenchWithLatinTitle = GameMetadata(
            originalName: "CLANNAD",
            localizedName: "CLANNAD",
            summary: "Un roman visuel dramatique suivant la vie de Tomoya Okazaki au lycée et au-delà.",
            source: .vndb,
            externalId: "v4"
        )
        #expect(!GameMetadataService.needsLocalizationEnrichment(vndbFrenchWithLatinTitle, language: .other("fr")))

        let bgmChineseOnly = GameMetadata(
            originalName: "CLANNAD",
            chineseName: "团子大家族",
            localizedName: "团子大家族",
            summary: "讲述冈崎朋也在光坂高校与同学们相遇的故事。",
            source: .bgm,
            externalId: "13"
        )
        #expect(GameMetadataService.needsLocalizationEnrichment(bgmChineseOnly, language: .ja))

        let missingSummary = GameMetadata(originalName: "CLANNAD", localizedName: "CLANNAD", source: .steam)
        #expect(GameMetadataService.needsLocalizationEnrichment(missingSummary, language: .en))
    }

    @Test func preEnrichCandidatesMergesSameWorkInChineseAndJapanese() {
        let vndbAnchor = GameMetadataCandidate(
            id: "vndb:v20424",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                summary: "During summer vacation, Hairi travels to Torishirojima island.",
                tags: ["Romance"],
                coverURL: "https://example.com/vndb.jpg",
                source: .vndb,
                externalId: "v20424"
            ),
            aliases: ["サマーポケッツ", "Summer Pockets"]
        )
        let steamNoSummary = GameMetadataCandidate(
            id: "steam:897220",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                summary: nil,
                source: .steam,
                externalId: "897220"
            ),
            aliases: ["Summer Pockets"]
        )
        let nextmoeWork = NextmoeResolvedWork(
            candidate: GameMetadataCandidate(
                id: "kun:1001",
                displayName: "夏日口袋",
                metadata: GameMetadata(
                    originalName: "Summer Pockets",
                    chineseName: "夏日口袋",
                    localizedName: "夏日口袋",
                    summary: "为了整理外婆的遗物，主角前往鸟白岛度过一个特别的夏天。",
                    tags: ["恋爱", "日常"],
                    source: .kun,
                    externalId: "1001"
                ),
                aliases: ["Summer Pockets", "サマーポケッツ"]
            ),
            vndbId: "v20424",
            bgmId: nil
        )

        let enrichedZh = GameMetadataService.preEnrichCandidatesInBatch(
            [vndbAnchor, steamNoSummary, nextmoeWork.candidate],
            nextmoeWorks: [nextmoeWork],
            language: .zhHans
        )

        let resolvedVndb = enrichedZh.first(where: { $0.id == "vndb:v20424" })
        #expect(resolvedVndb?.displayName == "夏日口袋")
        #expect(resolvedVndb?.metadata.summary?.contains("鸟白岛") == true)
        #expect(!GameMetadataService.needsLocalizationEnrichment(
            resolvedVndb?.metadata ?? vndbAnchor.metadata,
            language: .zhHans
        ))

        let resolvedSteam = enrichedZh.first(where: { $0.id == "steam:897220" })
        #expect(resolvedSteam?.metadata.summary?.contains("鸟白岛") == true)

        // 日语系统下，当同批次既有中文又有日文候选项时应优先选取日语标题与日语简介
        let japaneseSteam = GameMetadataCandidate(
            id: "steam:897220",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                summary: "親戚の蔵整理のため、鳥白島を訪れた鷹原羽依里の夏休みの物語です。",
                tags: ["アドベンチャー"],
                source: .steam,
                externalId: "897220"
            ),
            aliases: ["Summer Pockets"]
        )
        let enrichedJa = GameMetadataService.preEnrichCandidatesInBatch(
            [vndbAnchor, nextmoeWork.candidate, japaneseSteam],
            nextmoeWorks: [nextmoeWork],
            language: .ja
        )
        let jaVndb = enrichedJa.first(where: { $0.id == "vndb:v20424" })
        #expect(jaVndb?.metadata.summary?.contains("夏休み") == true)
    }

    @Test func searchStreamEmitsFastResultsBeforeSlowSourcesFinish() async {
        GameMetadataService.clearCachesForTesting()

        let fastCandidate = GameMetadataCandidate(
            id: "bgm:99001",
            displayName: "夏日口袋",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                chineseName: "夏日口袋",
                localizedName: "夏日口袋",
                releaseDate: "2018-06-29",
                score: 8.6,
                summary: "为了整理祖母的遗物，主角独自前往鸟白岛度过最后的暑假。",
                tags: ["Galgame"],
                source: .bgm,
                externalId: "99001"
            ),
            aliases: ["Summer Pockets"]
        )
        let slowVndb = GameMetadataCandidate(
            id: "vndb:v20424",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                summary: "During summer vacation, Hairi travels to Torishirojima island.",
                tags: ["Romance"],
                coverURL: "https://example.com/vndb.jpg",
                source: .vndb,
                externalId: "v20424"
            ),
            aliases: ["Summer Pockets", "サマーポケッツ"]
        )

        var emissions: [[GameMetadataCandidate]] = []
        let stream = GameMetadataService.searchStream(
            query: "stream-fast-slow-unique",
            language: .zhHans,
            deadline: .seconds(2),
            useCache: false,
            sourceTasks: [
                {
                    try? await Task.sleep(for: .milliseconds(10))
                    return .candidates([fastCandidate])
                },
                {
                    try? await Task.sleep(for: .milliseconds(150))
                    return .candidates([slowVndb])
                }
            ]
        )
        for await batch in stream {
            emissions.append(batch)
        }

        #expect(emissions.count == 2)
        #expect(emissions[0].map(\.id) == ["bgm:99001"])
        #expect(emissions[1].count == 2)
        let mergedVndb = emissions[1].first(where: { $0.id == "vndb:v20424" })
        #expect(mergedVndb?.displayName == "夏日口袋")
        #expect(mergedVndb?.metadata.summary?.contains("鸟白岛") == true)
    }

    @Test func searchStreamCutsOffStalledSourceAtDeadline() async {
        GameMetadataService.clearCachesForTesting()

        let fastCandidate = GameMetadataCandidate(
            id: "steam:897220",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                source: .steam,
                externalId: "897220"
            )
        )

        let clock = ContinuousClock()
        let start = clock.now
        var emissions: [[GameMetadataCandidate]] = []

        let stream = GameMetadataService.searchStream(
            query: "stream-deadline-unique",
            language: .zhHans,
            deadline: .milliseconds(120),
            useCache: false,
            sourceTasks: [
                {
                    .candidates([fastCandidate])
                },
                {
                    try? await Task.sleep(for: .seconds(10))
                    return .candidates([])
                }
            ]
        )
        for await batch in stream {
            emissions.append(batch)
        }

        let elapsed = start.duration(to: clock.now)
        #expect(elapsed < .seconds(2))
        #expect(emissions.last?.map(\.id) == ["steam:897220"])
    }

    @Test func searchStreamUsesInMemoryCacheOnRepeatedQuery() async {
        GameMetadataService.clearCachesForTesting()
        let callCount = OSAllocatedUnfairLock(initialState: 0)
        let sample = GameMetadataCandidate(
            id: "bgm:777",
            displayName: "CLANNAD",
            metadata: GameMetadata(
                originalName: "CLANNAD",
                chineseName: "团子大家族",
                localizedName: "团子大家族",
                summary: "讲述冈崎朋也在光坂高校与同学们相遇的故事。",
                source: .bgm,
                externalId: "777"
            )
        )

        let makeStream: () -> AsyncStream<[GameMetadataCandidate]> = {
            GameMetadataService.searchStream(
                query: "cache-test-clannad",
                language: .zhHans,
                deadline: .seconds(2),
                useCache: true,
                sourceTasks: [
                    {
                        callCount.withLock { $0 += 1 }
                        return .candidates([sample])
                    }
                ]
            )
        }

        var first: [GameMetadataCandidate] = []
        for await batch in makeStream() { first = batch }
        var second: [GameMetadataCandidate] = []
        for await batch in makeStream() { second = batch }

        #expect(first.map(\.id) == ["bgm:777"])
        #expect(second.map(\.id) == ["bgm:777"])
        #expect(callCount.withLock { $0 } == 1)
    }

    @Test func preEnrichCandidatesFillsMissingKunMetadataFromInBatchMatches() {
        let kunWork = NextmoeResolvedWork(
            candidate: GameMetadataCandidate(
                id: "kun:2002",
                displayName: "夏日口袋",
                metadata: GameMetadata(
                    originalName: "サマーポケッツ",
                    chineseName: "夏日口袋",
                    localizedName: "夏日口袋",
                    summary: "为了整理祖母的遗物，主角独自前往鸟白岛度过最后的暑假。",
                    source: .kun,
                    externalId: "2002"
                ),
                aliases: ["Summer Pockets", "サマーポケッツ"]
            ),
            vndbId: "v20424",
            bgmId: nil
        )
        let vndbDonor = GameMetadataCandidate(
            id: "vndb:v20424",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                releaseDate: "2018-06-29",
                score: 8.45,
                summary: "During summer vacation, Hairi travels to Torishirojima island.",
                tags: ["Romance", "Summer"],
                coverURL: "https://example.com/vndb.jpg",
                source: .vndb,
                externalId: "v20424"
            ),
            aliases: ["Summer Pockets", "サマーポケッツ"]
        )

        let enriched = GameMetadataService.preEnrichCandidatesInBatch(
            [kunWork.candidate, vndbDonor],
            nextmoeWorks: [kunWork],
            language: .zhHans
        )

        let resolvedKun = enriched.first(where: { $0.id == "kun:2002" })
        #expect(resolvedKun?.displayName == "夏日口袋")
        #expect(resolvedKun?.metadata.summary?.contains("鸟白岛") == true)
        #expect(resolvedKun?.metadata.releaseDate == "2018-06-29")
        #expect(resolvedKun?.metadata.score == 8.45)
        #expect(resolvedKun?.metadata.tags.contains("Romance") == true)
    }

    @Test func nextmoeIntroPrefersTargetLanguageEvenWhenMachineTranslatedOverEnglish() {
        let intros: [(lang: String, value: String, isMachine: Bool?)] = [
            (lang: "en", value: "English human introduction.", isMachine: false),
            (lang: "ja", value: "日本語の公式紹介文です。", isMachine: false),
            (lang: "zh-Hans", value: "简体中文机翻简介。", isMachine: true)
        ]

        #expect(GameMetadataNextmoeSource.resolvePreferredIntro(from: intros, language: .zhHant) == "简体中文机翻简介。")
        #expect(GameMetadataNextmoeSource.resolvePreferredIntro(from: intros, language: .zhHans) == "简体中文机翻简介。")
        #expect(GameMetadataNextmoeSource.resolvePreferredIntro(from: intros, language: .ja) == "日本語の公式紹介文です。")
        #expect(GameMetadataNextmoeSource.resolvePreferredIntro(from: intros, language: .en) == "English human introduction.")

        let noChinese: [(lang: String, value: String, isMachine: Bool?)] = [
            (lang: "en", value: "English human introduction.", isMachine: false),
            (lang: "ja", value: "日本語の公式紹介文です。", isMachine: false)
        ]
        #expect(GameMetadataNextmoeSource.resolvePreferredIntro(from: noChinese, language: .zhHant) == "English human introduction.")
        #expect(GameMetadataNextmoeSource.resolvePreferredIntro(from: noChinese, language: .zhHans) == "English human introduction.")

        let mixedZh: [(lang: String, value: String, isMachine: Bool?)] = [
            (lang: "zh-Hans", value: "机翻简介。", isMachine: true),
            (lang: "zh-Hans", value: "人工校对简介。", isMachine: false)
        ]
        #expect(GameMetadataNextmoeSource.resolvePreferredIntro(from: mixedZh, language: .zhHans) == "人工校对简介。")
    }

    @Test func mergeMatchingCandidatesUsesEnrichedSameSourceOverLightweightPlaceholder() {
        let lightweightSteam = GameMetadataCandidate(
            id: "steam:897220",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                summary: nil,
                source: .steam,
                externalId: "897220"
            )
        )
        let fullSteam = GameMetadataCandidate(
            id: "steam:897220",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                chineseName: "夏日口袋",
                localizedName: "Summer Pockets",
                summary: "这是来自 Steam 的简体中文游戏简介，讲述主角在鸟白岛度过夏天的故事。",
                source: .steam,
                externalId: "897220"
            ),
            aliases: ["Summer Pockets"]
        )
        let kunEnglish = GameMetadataCandidate(
            id: "kun:4",
            displayName: "Summer Pockets",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                localizedName: "Summer Pockets",
                summary: "Summer Pockets is set on an isolated island during summer vacation.",
                source: .kun,
                externalId: "4"
            ),
            aliases: ["Summer Pockets"]
        )

        let mergedSteam = GameMetadataService.mergeMatchingCandidates(
            anchor: lightweightSteam,
            candidates: [lightweightSteam, fullSteam, kunEnglish],
            language: .zhHans,
            verifiedSameWorkIDs: [fullSteam.id]
        )
        #expect(mergedSteam.summary?.contains("Steam") == true)

        let lightweightYmgal = GameMetadataCandidate(
            id: "ymgal:123",
            displayName: "夏日口袋",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                chineseName: "夏日口袋",
                localizedName: "夏日口袋",
                summary: nil,
                source: .ymgal,
                externalId: "123"
            )
        )
        let fullYmgal = GameMetadataCandidate(
            id: "ymgal:123",
            displayName: "夏日口袋",
            metadata: GameMetadata(
                originalName: "Summer Pockets",
                chineseName: "夏日口袋",
                localizedName: "夏日口袋",
                summary: "这是来自 YMGal 的简体中文游戏简介，讲述主角在鸟白岛度过夏天的故事。",
                source: .ymgal,
                externalId: "123"
            )
        )

        let mergedYmgal = GameMetadataService.mergeMatchingCandidates(
            anchor: lightweightYmgal,
            candidates: [lightweightYmgal, fullYmgal, kunEnglish],
            language: .zhHans,
            verifiedSameWorkIDs: [fullYmgal.id]
        )
        #expect(mergedYmgal.summary?.contains("YMGal") == true)
    }

    @Test func mergeMatchingCandidatesSummaryFollowsCNJPENThenEnglishFallback() {
        let zhHantText = "這是講述少年在海邊小鎮度過最後一個夏天並尋找回憶的視覺小說故事。"
        let zhHansText = "这是讲述少年在海边小镇度过最后一个夏天并寻找回忆的视觉小说故事。"
        let jaText = "これは海辺の町で過ごす最後の夏と記憶をめぐるビジュアルノベルです。"
        let enText = "A visual novel set in a quiet coastal town during the final summer before graduation."

        let bgmHant = GameMetadataCandidate(
            id: "bgm:1",
            displayName: "Summer Pockets",
            metadata: GameMetadata(originalName: "Summer Pockets", localizedName: "Summer Pockets", summary: zhHantText, source: .bgm, externalId: "1")
        )
        let steamHans = GameMetadataCandidate(
            id: "steam:1",
            displayName: "Summer Pockets",
            metadata: GameMetadata(originalName: "Summer Pockets", localizedName: "Summer Pockets", summary: zhHansText, source: .steam, externalId: "1")
        )
        let kunJa = GameMetadataCandidate(
            id: "kun:1",
            displayName: "Summer Pockets",
            metadata: GameMetadata(originalName: "Summer Pockets", localizedName: "Summer Pockets", summary: jaText, source: .kun, externalId: "1")
        )
        let vndbEn = GameMetadataCandidate(
            id: "vndb:v1",
            displayName: "Summer Pockets",
            metadata: GameMetadata(originalName: "Summer Pockets", localizedName: "Summer Pockets", summary: enText, source: .vndb, externalId: "v1")
        )

        // zhHant: zh-Hant > zh-Hans > en > ja
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: vndbEn,
            candidates: [vndbEn, kunJa, steamHans, bgmHant],
            language: .zhHant
        ).summary == zhHantText)
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: vndbEn,
            candidates: [vndbEn, kunJa, steamHans],
            language: .zhHant
        ).summary == zhHansText)
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: vndbEn,
            candidates: [kunJa, vndbEn],
            language: .zhHant
        ).summary == enText)

        // zhHans: zh-Hans > zh-Hant > en > ja
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: vndbEn,
            candidates: [vndbEn, kunJa, bgmHant, steamHans],
            language: .zhHans
        ).summary == zhHansText)
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: vndbEn,
            candidates: [vndbEn, kunJa, bgmHant],
            language: .zhHans
        ).summary == zhHantText)
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: vndbEn,
            candidates: [kunJa, vndbEn],
            language: .zhHans
        ).summary == enText)

        // ja: ja > en > zh-Hans
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: vndbEn,
            candidates: [vndbEn, steamHans, kunJa],
            language: .ja
        ).summary == jaText)
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: steamHans,
            candidates: [steamHans, vndbEn],
            language: .ja
        ).summary == enText)

        // en: en
        #expect(GameMetadataService.mergeMatchingCandidates(
            anchor: steamHans,
            candidates: [bgmHant, steamHans, kunJa, vndbEn],
            language: .en
        ).summary == enText)
    }
}
