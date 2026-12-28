//
//  GameMetadataSources.swift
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

/// 负责向 Bangumi、VNDB、YMGal、DLsite 发起多语言 HTTP 请求并转换为统一候选模型
enum GameMetadataSources {
    private static let userAgent = "Whisky/2.3.5 (https://github.com/Whisky-App/Whisky)"
    static let searchTimeout: TimeInterval = 5
    static let detailTimeout: TimeInterval = 8
    private static let sensitiveTags: Set<String> = ["台独", "港独", "藏独", "分裂", "反华", "辱华"]

    static let metadataSession: URLSession = {
        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 6
        config.timeoutIntervalForResource = 10
        config.httpMaximumConnectionsPerHost = 6
        config.waitsForConnectivity = false
        config.urlCache = URLCache(memoryCapacity: 16 * 1024 * 1024, diskCapacity: 0)
        return URLSession(configuration: config)
    }()

    // MARK: - Bangumi API

    static func searchBangumi(
        query: String,
        language: PreferredMetadataLanguage,
        limit: Int = 8
    ) async -> [GameMetadataCandidate] {
        guard let url = URL(string: "https://api.bgm.tv/v0/search/subjects?limit=\(limit)") else {
            return []
        }
        let body: [String: Any] = ["keyword": query, "filter": ["type": [4]]]
        guard let data = await postJSON(url: url, body: body, timeoutInterval: searchTimeout),
              let response = try? JSONDecoder().decode(BgmSearchResponse.self, from: data) else {
            return []
        }
        return response.data.map { transformBangumiSubject($0, language: language) }
    }

    static func fetchBangumiById(
        _ subjectId: String,
        language: PreferredMetadataLanguage
    ) async -> GameMetadataCandidate? {
        let trimmed = subjectId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let url = URL(string: "https://api.bgm.tv/v0/subjects/\(trimmed)"),
              let data = await getRequest(
                  url: url,
                  headers: ["Accept": "application/json"],
                  timeoutInterval: detailTimeout
              ),
              let subject = try? JSONDecoder().decode(BgmSubject.self, from: data) else {
            return nil
        }
        return transformBangumiSubject(subject, language: language)
    }

    private static func transformBangumiSubject(
        _ subject: BgmSubject,
        language: PreferredMetadataLanguage
    ) -> GameMetadataCandidate {
        let nameCn = subject.nameCn?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanCn = (nameCn?.isEmpty == false) ? nameCn : nil
        let tags = (subject.tags ?? [])
            .filter { ($0.totalCount ?? 0) != 1 && !sensitiveTags.contains($0.name) }
            .map(\.name)
        let score = (subject.rating?.score ?? 0) > 0 ? subject.rating?.score : nil
        let developer = extractBangumiDeveloper(subject.infobox)

        // 中文系统使用 Bangumi 中文标题与简介；日语系统优先原名，并在简介确实为日语时保留
        let localizedTitle = language.isChinese ? (cleanCn ?? subject.name) : subject.name
        let cleanedSummary = GameMetadataExtractor.cleanMarkup(subject.summary)
        let summary: String?
        if language.isChinese {
            summary = cleanedSummary
        } else if language.isJapanese,
                  let cleanedSummary,
                  GameMetadataExtractor.matchesPreferredLanguage(cleanedSummary, language: .ja) {
            summary = cleanedSummary
        } else {
            summary = nil
        }
        let metadata = GameMetadata(
            originalName: subject.name,
            chineseName: cleanCn,
            localizedName: localizedTitle,
            developer: developer,
            releaseDate: subject.date,
            score: score,
            summary: summary,
            tags: language.isChinese ? Array(tags.prefix(20)) : [],
            coverURL: subject.images?.large,
            source: .bgm,
            externalId: String(subject.id)
        )
        let aliases = [subject.name, cleanCn].compactMap { $0 }
        return GameMetadataCandidate(
            id: "bgm:\(subject.id)",
            displayName: localizedTitle,
            metadata: metadata,
            aliases: aliases
        )
    }

    private static func extractBangumiDeveloper(_ infobox: [BgmInfoboxItem]?) -> String? {
        let keywords: Set<String> = ["开发", "游戏开发商", "开发商"]
        guard let items = infobox else { return nil }
        var devs: [String] = []
        for item in items where keywords.contains(item.key) {
            if let text = item.value?.stringValue {
                let parts = text
                    .components(separatedBy: CharacterSet(charactersIn: "、×"))
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                devs.append(contentsOf: parts)
            }
        }
        var seen = Set<String>()
        let unique = devs.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : unique.joined(separator: "/")
    }

    // MARK: - VNDB API

    static func searchVNDB(
        query: String,
        language: PreferredMetadataLanguage,
        limit: Int = 8
    ) async -> [GameMetadataCandidate] {
        guard let url = URL(string: "https://api.vndb.org/kana/vn") else { return [] }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let isId = Self.isVNDBIdentifier(trimmed)
        let fields = "id,titles.title,titles.latin,titles.lang,titles.main,aliases,image.url," +
            "released,rating,tags.name,tags.rating,tags.spoiler,description,developers.name,developers.original"
        var body: [String: Any] = [
            "filters": isId ? ["id", "=", trimmed.lowercased()] : ["search", "=", trimmed],
            "fields": fields,
            "results": limit
        ]
        if !isId { body["sort"] = "searchrank" }
        guard let data = await postJSON(url: url, body: body, timeoutInterval: searchTimeout),
              let response = try? JSONDecoder().decode(VndbResponse.self, from: data) else {
            return []
        }
        return response.results.map { transformVNDBItem($0, language: language) }
    }

    private static func transformVNDBItem(
        _ item: VndbItem,
        language: PreferredMetadataLanguage
    ) -> GameMetadataCandidate {
        let mainTitle = item.titles.first(where: { $0.main == true })?.title ?? item.titles.first?.title ?? item.id
        let zhLangs: Set<String> = ["zh-Hans", "zh-Hant", "zh"]
        let zhTitle = item.titles.first(where: { zhLangs.contains($0.lang) })?.title
        let preferredTitle = resolveVndbPreferredTitle(item: item, language: language, fallback: mainTitle)
        let tags = (item.tags ?? [])
            .filter { ($0.spoiler ?? 0) == 0 }
            .sorted { ($0.rating ?? 0) > ($1.rating ?? 0) }
            .map(\.name)
        let devNames = (item.developers ?? []).compactMap { dev -> String? in
            if language.isChinese || language.isJapanese,
               let orig = dev.original?.trimmingCharacters(in: .whitespacesAndNewlines),
               !orig.isEmpty {
                return orig
            }
            let name = dev.name.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? nil : name
        }
        let score = item.rating.map { (($0 / 10.0) * 100).rounded() / 100 }
        let metadata = GameMetadata(
            originalName: mainTitle,
            chineseName: zhTitle,
            localizedName: preferredTitle,
            developer: devNames.isEmpty ? nil : devNames.joined(separator: "/"),
            releaseDate: item.released,
            score: score,
            summary: GameMetadataExtractor.cleanMarkup(item.description),
            tags: Array(tags.prefix(20)),
            coverURL: item.image?.url,
            source: .vndb,
            externalId: item.id
        )
        var allAliases = item.titles.flatMap { [$0.title, $0.latin].compactMap { $0 } }
        allAliases.append(contentsOf: item.aliases ?? [])
        return GameMetadataCandidate(
            id: "vndb:\(item.id)",
            displayName: preferredTitle,
            metadata: metadata,
            aliases: allAliases
        )
    }

    private static func resolveVndbPreferredTitle(
        item: VndbItem,
        language: PreferredMetadataLanguage,
        fallback: String
    ) -> String {
        for code in language.vndbLanguageCodes {
            if let match = item.titles.first(where: { $0.lang.lowercased() == code.lowercased() }) {
                return match.title
            }
        }
        if let latin = item.titles.compactMap(\.latin).first(where: { !$0.isEmpty }) {
            return latin
        }
        return fallback
    }

    // MARK: - YMGal API

    static func searchYMGal(query: String, limit: Int = 6) async -> [GameMetadataCandidate] {
        guard let token = await YMGalTokenProvider.shared.getToken(),
              var components = URLComponents(string: "https://www.ymgal.games/open/archive/search-game") else {
            return []
        }
        components.queryItems = [
            URLQueryItem(name: "mode", value: "list"),
            URLQueryItem(name: "keyword", value: query),
            URLQueryItem(name: "pageNum", value: "1"),
            URLQueryItem(name: "pageSize", value: String(limit))
        ]
        guard let url = components.url,
              let data = await getRequest(
                  url: url,
                  headers: [
                      "Authorization": "Bearer \(token)",
                      "version": "1",
                      "Accept": "application/json;charset=utf-8"
                  ],
                  timeoutInterval: searchTimeout
              ),
              let envelope = try? JSONDecoder().decode(YmgalEnvelope<YmgalPage>.self, from: data),
              let list = envelope.data?.result, !list.isEmpty else {
            return []
        }

        return list.map { item -> GameMetadataCandidate in
            let zhName = item.chineseName?.trimmingCharacters(in: .whitespacesAndNewlines)
            let cleanZh = (zhName?.isEmpty == false) ? zhName : nil
            let metadata = GameMetadata(
                originalName: item.name,
                chineseName: cleanZh,
                localizedName: cleanZh ?? item.name,
                developer: item.orgName,
                releaseDate: item.releaseDate,
                coverURL: item.mainImg,
                source: .ymgal,
                externalId: String(item.id)
            )
            return GameMetadataCandidate(
                id: "ymgal:\(item.id)",
                displayName: cleanZh ?? item.name,
                metadata: metadata,
                aliases: [item.name, cleanZh].compactMap { $0 }
            )
        }
    }

    static func fetchYMGalDetail(gid: Int) async -> (summary: String?, coverURL: String?)? {
        guard let token = await YMGalTokenProvider.shared.getToken(),
              let url = URL(string: "https://www.ymgal.games/open/archive?gid=\(gid)"),
              let data = await getRequest(
                  url: url,
                  headers: [
                      "Authorization": "Bearer \(token)",
                      "version": "1",
                      "Accept": "application/json;charset=utf-8"
                  ],
                  timeoutInterval: detailTimeout
              ),
              let envelope = try? JSONDecoder().decode(YmgalEnvelope<YmgalArchiveData>.self, from: data),
              let detail = envelope.data?.game else {
            return nil
        }
        return (GameMetadataExtractor.cleanMarkup(detail.introduction), detail.mainImg?.trimmedNonEmpty)
    }

    private actor YMGalTokenProvider {
        static let shared = YMGalTokenProvider()

        private var cached: (token: String, expiresAt: Date)?
        private var inFlightTask: Task<String?, Never>?

        func getToken() async -> String? {
            if let cached, cached.expiresAt > Date.now {
                return cached.token
            }
            if let inFlightTask {
                return await inFlightTask.value
            }
            let task = Task<String?, Never> {
                var components = URLComponents(string: "https://www.ymgal.games/oauth/token")
                components?.queryItems = [
                    URLQueryItem(name: "grant_type", value: "client_credentials"),
                    URLQueryItem(name: "client_id", value: "ymgal"),
                    URLQueryItem(name: "client_secret", value: "luna0327"),
                    URLQueryItem(name: "scope", value: "public")
                ]
                guard let url = components?.url,
                      let data = await GameMetadataSources.getRequest(
                          url: url,
                          timeoutInterval: GameMetadataSources.searchTimeout
                      ),
                      let resp = try? JSONDecoder().decode(YmgalTokenResponse.self, from: data) else {
                    return nil
                }
                let ttl = max(60, min(resp.expiresIn ?? 1800, 7200) - 60)
                store(token: resp.accessToken, expiresAt: Date.now.addingTimeInterval(ttl))
                return resp.accessToken
            }
            inFlightTask = task
            let token = await task.value
            inFlightTask = nil
            return token
        }

        private func store(token: String, expiresAt: Date) {
            cached = (token, expiresAt)
        }
    }

    // MARK: - DLsite API

    static func fetchDLsite(
        productId: String,
        language: PreferredMetadataLanguage
    ) async -> GameMetadataCandidate? {
        let normalized = productId.uppercased()
        for locale in language.dlsiteLocales {
            if let info = await fetchDLsiteInfo(productId: normalized, locale: locale) {
                let title = info.workName ?? info.productName ?? normalized
                let metadata = GameMetadata(
                    originalName: title,
                    chineseName: locale.hasPrefix("zh") ? title : nil,
                    localizedName: title,
                    developer: info.makerName ?? info.circle ?? info.brand,
                    releaseDate: info.registDate.map { String($0.prefix(10)) },
                    summary: GameMetadataExtractor.cleanMarkup(info.description),
                    tags: info.genre ?? [],
                    coverURL: normalizeProtocolRelativeURL(info.workImage),
                    source: .dlsite,
                    externalId: normalized
                )
                return GameMetadataCandidate(
                    id: "dlsite:\(normalized)",
                    displayName: title,
                    metadata: metadata,
                    aliases: [title]
                )
            }
        }
        return nil
    }

    private static func fetchDLsiteInfo(productId: String, locale: String) async -> DlsiteProductInfo? {
        var components = URLComponents(string: "https://www.dlsite.com/maniax/product/info/ajax")
        components?.queryItems = [
            URLQueryItem(name: "product_id", value: productId),
            URLQueryItem(name: "locale", value: locale)
        ]
        guard let url = components?.url,
              let data = await getRequest(
                  url: url,
                  headers: [
                      "Accept": "application/json",
                      "Cookie": "adultchecked=1; locale=\(locale)"
                  ],
                  timeoutInterval: detailTimeout
              ),
              let map = try? JSONDecoder().decode([String: DlsiteProductInfo].self, from: data) else {
            return nil
        }
        return map[productId]
    }

    private static func normalizeProtocolRelativeURL(_ raw: String?) -> String? {
        guard let value = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else {
            return nil
        }
        return value.hasPrefix("//") ? "https:\(value)" : value
    }

    // MARK: - HTTP 与 ID 校验辅助

    static func isAllASCIIDigits<S: StringProtocol>(_ text: S) -> Bool {
        !text.isEmpty && text.unicodeScalars.allSatisfy { $0.value >= 0x30 && $0.value <= 0x39 }
    }

    static func isVNDBIdentifier(_ text: String) -> Bool {
        guard let first = text.first, first == "v" || first == "V" else { return false }
        return isAllASCIIDigits(text.dropFirst())
    }

    static func getRequest(
        url: URL,
        headers: [String: String] = [:],
        timeoutInterval: TimeInterval = searchTimeout
    ) async -> Data? {
        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutInterval
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        return await performRequest(request)
    }

    private static func postJSON(
        url: URL,
        body: [String: Any],
        timeoutInterval: TimeInterval = searchTimeout
    ) async -> Data? {
        guard let jsonData = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.httpBody = jsonData
        request.timeoutInterval = timeoutInterval
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        return await performRequest(request)
    }

    private static func performRequest(_ request: URLRequest) async -> Data? {
        guard let (data, response) = try? await metadataSession.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200..<300).contains(httpResponse.statusCode) else {
            return nil
        }
        return data
    }
}

// MARK: - 解码模型 (Codable DTO)

private struct BgmSearchResponse: Decodable { let data: [BgmSubject] }
private struct BgmSubject: Decodable {
    let id: Int; let name: String; let nameCn: String?; let summary: String?
    let date: String?; let images: BgmImages?; let rating: BgmRating?
    let tags: [BgmTag]?; let infobox: [BgmInfoboxItem]?
    enum CodingKeys: String, CodingKey {
        case id, name, summary, date, images, rating, tags, infobox; case nameCn = "name_cn"
    }
}
private struct BgmImages: Decodable { let large: String? }
private struct BgmRating: Decodable { let score: Double? }
private struct BgmTag: Decodable {
    let name: String; let totalCount: Int?
    enum CodingKeys: String, CodingKey { case name; case totalCount = "total_count" }
}
private struct BgmInfoboxItem: Decodable { let key: String; let value: BgmInfoboxValue? }
private enum BgmInfoboxValue: Decodable {
    case string(String), ignored
    var stringValue: String? { if case let .string(text) = self { return text }; return nil }
    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let text = try? container.decode(String.self) { self = .string(text) } else { self = .ignored }
    }
}

private struct VndbResponse: Decodable { let results: [VndbItem] }
private struct VndbItem: Decodable {
    let id: String; let titles: [VndbTitle]; let aliases: [String]?
    let image: VndbImage?; let released: String?; let rating: Double?
    let tags: [VndbTag]?; let description: String?; let developers: [VndbDeveloper]?
}
private struct VndbTitle: Decodable { let title: String; let latin: String?; let lang: String; let main: Bool? }
private struct VndbImage: Decodable { let url: String? }
private struct VndbTag: Decodable { let name: String; let rating: Double?; let spoiler: Int? }
private struct VndbDeveloper: Decodable { let name: String; let original: String? }

private struct YmgalTokenResponse: Decodable {
    let accessToken: String
    let expiresIn: TimeInterval?
    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case expiresIn = "expires_in"
    }
}
private struct YmgalEnvelope<T: Decodable>: Decodable { let data: T? }
private struct YmgalPage: Decodable { let result: [YmgalListItem] }
private struct YmgalListItem: Decodable {
    let id: Int; let name: String; let chineseName: String?; let orgName: String?
    let releaseDate: String?; let mainImg: String?
}
private struct YmgalArchiveData: Decodable { let game: YmgalGameDetail? }
private struct YmgalGameDetail: Decodable { let introduction: String?; let mainImg: String? }

private struct DlsiteProductInfo: Decodable {
    let workName: String?; let productName: String?; let workImage: String?; let circle: String?
    let brand: String?; let makerName: String?; let description: String?; let registDate: String?
    let genre: [String]?
    enum CodingKeys: String, CodingKey {
        case circle, brand, description, genre
        case workName = "work_name"; case productName = "product_name"; case workImage = "work_image"
        case makerName = "maker_name"; case registDate = "regist_date"
    }
}
