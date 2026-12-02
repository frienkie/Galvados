import Foundation
import Testing
@testable import GalvadosKit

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
}
