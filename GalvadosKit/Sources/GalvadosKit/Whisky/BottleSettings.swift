//
//  BottleSettings.swift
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
import SemanticVersion
import os.log

/// 游戏元数据来源枚举
public enum MetadataSource: String, Codable, CaseIterable, Hashable, Sendable {
    case steam
    case bgm
    case vndb
    case kun
    case ymgal
    case dlsite
    case custom

    /// 数据源展示名称
    public var displayName: String {
        switch self {
        case .steam:
            return "Steam"
        case .bgm:
            return "Bangumi"
        case .vndb:
            return "VNDB"
        case .kun:
            return "Kungal"
        case .ymgal:
            return "YMGal"
        case .dlsite:
            return "DLsite"
        case .custom:
            return "Custom"
        }
    }

    /// 根据外部条目 ID 生成对应的源站点页面链接
    public func externalURL(for externalId: String) -> URL? {
        let trimmed = externalId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        switch self {
        case .steam:
            return URL(string: "https://store.steampowered.com/app/\(trimmed)")
        case .bgm:
            return URL(string: "https://bgm.tv/subject/\(trimmed)")
        case .vndb:
            let normalized = trimmed.lowercased().hasPrefix("v") ? trimmed.lowercased() : "v\(trimmed)"
            return URL(string: "https://vndb.org/\(normalized)")
        case .kun:
            return URL(string: "https://www.kungal.com/galgame/\(trimmed)")
        case .ymgal:
            let normalized = trimmed.uppercased().hasPrefix("GA") ? trimmed.uppercased() : "GA\(trimmed)"
            return URL(string: "https://www.ymgal.games/\(normalized)")
        case .dlsite:
            let upper = trimmed.uppercased()
            let section = upper.hasPrefix("VJ") ? "pro" : "maniax"
            return URL(string: "https://www.dlsite.com/\(section)/work/=/product_id/\(upper).html")
        case .custom:
            return nil
        }
    }
}

/// 游戏基本元数据，持久化于容器 Metadata.plist 中
public struct GameMetadata: Codable, Hashable, Equatable, Sendable {
    public var originalName: String?
    public var chineseName: String?
    public var localizedName: String?
    public var developer: String?
    public var releaseDate: String?
    public var score: Double?
    public var summary: String?
    public var tags: [String]
    public var coverURL: String?
    public var localCoverFileName: String?
    public var source: MetadataSource
    public var externalId: String?

    public init(
        originalName: String? = nil,
        chineseName: String? = nil,
        localizedName: String? = nil,
        developer: String? = nil,
        releaseDate: String? = nil,
        score: Double? = nil,
        summary: String? = nil,
        tags: [String] = [],
        coverURL: String? = nil,
        localCoverFileName: String? = nil,
        source: MetadataSource = .custom,
        externalId: String? = nil
    ) {
        self.originalName = originalName
        self.chineseName = chineseName
        self.localizedName = localizedName
        self.developer = developer
        self.releaseDate = releaseDate
        self.score = score
        self.summary = summary
        self.tags = tags
        self.coverURL = coverURL
        self.localCoverFileName = localCoverFileName
        self.source = source
        self.externalId = externalId
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.originalName = try container.decodeIfPresent(String.self, forKey: .originalName)
        let decodedChinese = try container.decodeIfPresent(String.self, forKey: .chineseName)
        self.chineseName = decodedChinese
        self.localizedName = try container.decodeIfPresent(String.self, forKey: .localizedName) ?? decodedChinese
        self.developer = try container.decodeIfPresent(String.self, forKey: .developer)
        self.releaseDate = try container.decodeIfPresent(String.self, forKey: .releaseDate)
        self.score = try container.decodeIfPresent(Double.self, forKey: .score)
        self.summary = try container.decodeIfPresent(String.self, forKey: .summary)
        self.tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        self.coverURL = try container.decodeIfPresent(String.self, forKey: .coverURL)
        self.localCoverFileName = try container.decodeIfPresent(String.self, forKey: .localCoverFileName)
        let rawSource = try container.decodeIfPresent(String.self, forKey: .source)
        self.source = rawSource.flatMap(MetadataSource.init(rawValue:)) ?? .custom
        self.externalId = try container.decodeIfPresent(String.self, forKey: .externalId)
    }
}

public struct PinnedProgram: Codable, Hashable, Equatable, Sendable {
    public var name: String
    public var url: URL?
    public var removable: Bool
    public var metadata: GameMetadata?

    public init(name: String, url: URL, metadata: GameMetadata? = nil) {
        self.name = name
        self.url = url
        self.metadata = metadata
        do {
            let volume = try url.resourceValues(forKeys: [.volumeURLKey]).volume
            self.removable = try !(volume?.resourceValues(forKeys: [.volumeIsInternalKey]).volumeIsInternal ?? false)
        } catch {
            self.removable = false
        }
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        self.url = try container.decodeIfPresent(URL.self, forKey: .url)
        self.removable = try container.decodeIfPresent(Bool.self, forKey: .removable) ?? false
        self.metadata = try container.decodeIfPresent(GameMetadata.self, forKey: .metadata)
    }
}

public struct BottleInfo: Codable, Equatable {
    var name: String = "Bottle"
    var pins: [PinnedProgram] = []
    var blocklist: [URL] = []

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.name = try container.decodeIfPresent(String.self, forKey: .name) ?? "Bottle"
        self.pins = try container.decodeIfPresent([PinnedProgram].self, forKey: .pins) ?? []
        self.blocklist = try container.decodeIfPresent([URL].self, forKey: .blocklist) ?? []
    }
}

public enum WinVersion: String, CaseIterable, Codable, Sendable {
    case winXP = "winxp64"
    case win7 = "win7"
    case win8 = "win8"
    case win81 = "win81"
    case win10 = "win10"
    case win11 = "win11"

    public func pretty() -> String {
        switch self {
        case .winXP:
            return "Windows XP"
        case .win7:
            return "Windows 7"
        case .win8:
            return "Windows 8"
        case .win81:
            return "Windows 8.1"
        case .win10:
            return "Windows 10"
        case .win11:
            return "Windows 11"
        }
    }
}

public enum EnhancedSync: Codable, Equatable, Sendable {
    case none, esync, msync
}

public struct BottleWineConfig: Codable, Equatable {
    static let defaultWineVersion = SemanticVersion(11, 19, 0)
    var wineVersion: SemanticVersion = Self.defaultWineVersion
    var windowsVersion: WinVersion = .win10
    var enhancedSync: EnhancedSync = .msync
    var avxEnabled: Bool = false
    var locale: Locales = .auto
    // 可选实时超分辨率算法；为 nil 时表示未启用超分（按注册表 RetinaMode 决定标准或原生 Retina）
    var upscalingAlgorithm: UpscalingAlgorithm?
    // 是否在游戏画面左上角显示超分辨率生效状态与 FPS HUD
    var upscalingHud: Bool = false

    public init() {}

    // swiftlint:disable line_length
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.wineVersion = try container.decodeIfPresent(SemanticVersion.self, forKey: .wineVersion) ?? Self.defaultWineVersion
        self.windowsVersion = try container.decodeIfPresent(WinVersion.self, forKey: .windowsVersion) ?? .win10
        self.enhancedSync = try container.decodeIfPresent(EnhancedSync.self, forKey: .enhancedSync) ?? .msync
        self.avxEnabled = try container.decodeIfPresent(Bool.self, forKey: .avxEnabled) ?? false
        self.locale = try container.decodeIfPresent(Locales.self, forKey: .locale) ?? .auto
        self.upscalingAlgorithm = try container.decodeIfPresent(UpscalingAlgorithm.self, forKey: .upscalingAlgorithm)
        self.upscalingHud = try container.decodeIfPresent(Bool.self, forKey: .upscalingHud) ?? false
    }
    // swiftlint:enable line_length
}

public struct BottleMetalConfig: Codable, Equatable {
    var metalHud: Bool = false
    var metalTrace: Bool = false
    var dxrEnabled: Bool = false
    var metalFX: Bool = true
    var metal4Enabled: Bool = true
    var frameGeneration: Bool = false

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.metalHud = try container.decodeIfPresent(Bool.self, forKey: .metalHud) ?? false
        self.metalTrace = try container.decodeIfPresent(Bool.self, forKey: .metalTrace) ?? false
        self.dxrEnabled = try container.decodeIfPresent(Bool.self, forKey: .dxrEnabled) ?? false
        self.metalFX = try container.decodeIfPresent(Bool.self, forKey: .metalFX) ?? true
        self.metal4Enabled = try container.decodeIfPresent(Bool.self, forKey: .metal4Enabled) ?? true
        self.frameGeneration = try container.decodeIfPresent(Bool.self, forKey: .frameGeneration) ?? false
    }
}

public enum DXVKHUD: Codable, Equatable {
    case full, partial, fps, off
}

public enum GraphicsBackend: String, Codable, CaseIterable, Equatable, Sendable {
    case d3dMetal
    case dxmt
    case dxvk
    case wined3d

    public func pretty() -> String {
        switch self {
        case .d3dMetal:
            return "D3DMetal (GPTK)"
        case .dxmt:
            return "DXMT (Metal)"
        case .dxvk:
            return "DXVK (Vulkan)"
        case .wined3d:
            return "WineD3D (OpenGL)"
        }
    }
}

/// 每个游戏可选的图形渲染后端模式（默认“自动”按程序依赖检测最佳后端）
public enum ProgramGraphicsBackend: String, Codable, CaseIterable, Equatable, Sendable {
    case auto
    case d3dMetal
    case dxmt
    case dxvk
    case wined3d

    public var explicitBackend: GraphicsBackend? {
        switch self {
        case .auto: return nil
        case .d3dMetal: return .d3dMetal
        case .dxmt: return .dxmt
        case .dxvk: return .dxvk
        case .wined3d: return .wined3d
        }
    }

    public func pretty() -> String {
        switch self {
        case .auto:
            return String(localized: "program.graphicsBackend.auto", defaultValue: "Auto")
        case .d3dMetal:
            return GraphicsBackend.d3dMetal.pretty()
        case .dxmt:
            return GraphicsBackend.dxmt.pretty()
        case .dxvk:
            return GraphicsBackend.dxvk.pretty()
        case .wined3d:
            return GraphicsBackend.wined3d.pretty()
        }
    }
}

public struct BottleDXVKConfig: Codable, Equatable {
    var dxvkAsync: Bool = true
    var dxvkHud: DXVKHUD = .off

    public init() {}

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.dxvkAsync = try container.decodeIfPresent(Bool.self, forKey: .dxvkAsync) ?? true
        self.dxvkHud = try container.decodeIfPresent(DXVKHUD.self, forKey: .dxvkHud) ?? .off
    }
}

public struct BottleSettings: Codable, Equatable {
    static let defaultFileVersion = SemanticVersion(1, 0, 0)

    var fileVersion: SemanticVersion = Self.defaultFileVersion
    private var info: BottleInfo
    private var wineConfig: BottleWineConfig
    private var metalConfig: BottleMetalConfig
    private var dxvkConfig: BottleDXVKConfig

    public init() {
        self.info = BottleInfo()
        self.wineConfig = BottleWineConfig()
        self.metalConfig = BottleMetalConfig()
        self.dxvkConfig = BottleDXVKConfig()
    }

    // swiftlint:disable line_length
    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.fileVersion = try container.decodeIfPresent(SemanticVersion.self, forKey: .fileVersion) ?? Self.defaultFileVersion
        self.info = try container.decodeIfPresent(BottleInfo.self, forKey: .info) ?? BottleInfo()
        self.wineConfig = try container.decodeIfPresent(BottleWineConfig.self, forKey: .wineConfig) ?? BottleWineConfig()
        self.metalConfig = try container.decodeIfPresent(BottleMetalConfig.self, forKey: .metalConfig) ?? BottleMetalConfig()
        self.dxvkConfig = try container.decodeIfPresent(BottleDXVKConfig.self, forKey: .dxvkConfig) ?? BottleDXVKConfig()
    }
    // swiftlint:enable line_length

    /// The name of this bottle
    public var name: String {
        get { return info.name }
        set { info.name = newValue }
    }

    /// The version of wine used by this bottle
    public var wineVersion: SemanticVersion {
        get { return wineConfig.wineVersion }
        set { wineConfig.wineVersion = newValue }
    }

    /// The version of windows used by this bottle
    public var windowsVersion: WinVersion {
        get { return wineConfig.windowsVersion }
        set { wineConfig.windowsVersion = newValue }
    }

    public var avxEnabled: Bool {
        get { return wineConfig.avxEnabled }
        set { wineConfig.avxEnabled = newValue }
    }

    public var locale: Locales {
        get { return wineConfig.locale }
        set { wineConfig.locale = newValue }
    }

    /// 容器级实时超分辨率算法（nil 表示关闭超分）
    public var upscalingAlgorithm: UpscalingAlgorithm? {
        get { return wineConfig.upscalingAlgorithm }
        set { wineConfig.upscalingAlgorithm = newValue }
    }

    /// 是否在游戏画面左上角显示超分辨率状态与 FPS HUD
    public var upscalingHud: Bool {
        get { return wineConfig.upscalingHud }
        set { wineConfig.upscalingHud = newValue }
    }

    /// The pinned programs on this bottle
    public var pins: [PinnedProgram] {
        get { return info.pins }
        set { info.pins = newValue }
    }

    /// The blocked applicaitons on this bottle
    public var blocklist: [URL] {
        get { return info.blocklist }
        set { info.blocklist = newValue }
    }

    public var enhancedSync: EnhancedSync {
        get { return wineConfig.enhancedSync }
        set { wineConfig.enhancedSync = newValue }
    }

    public var metalHud: Bool {
        get { return metalConfig.metalHud }
        set { metalConfig.metalHud = newValue }
    }

    public var metalTrace: Bool {
        get { return metalConfig.metalTrace }
        set { metalConfig.metalTrace = newValue }
    }

    public var dxrEnabled: Bool {
        get { return metalConfig.dxrEnabled }
        set { metalConfig.dxrEnabled = newValue }
    }

    public var metalFX: Bool {
        get { return metalConfig.metalFX }
        set { metalConfig.metalFX = newValue }
    }

    public var metal4Enabled: Bool {
        get { return metalConfig.metal4Enabled }
        set { metalConfig.metal4Enabled = newValue }
    }

    public var frameGeneration: Bool {
        get { return metalConfig.frameGeneration }
        set { metalConfig.frameGeneration = newValue }
    }

    public var dxvkAsync: Bool {
        get { return dxvkConfig.dxvkAsync }
        set { dxvkConfig.dxvkAsync = newValue }
    }

    public var dxvkHud: DXVKHUD {
        get {  return dxvkConfig.dxvkHud }
        set { dxvkConfig.dxvkHud = newValue }
    }

    @discardableResult
    public static func decode(from metadataURL: URL) throws -> BottleSettings {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: metadataURL.path(percentEncoded: false)) else {
            let settings = BottleSettings()
            let parentDir = metadataURL.deletingLastPathComponent()
            if fileManager.fileExists(atPath: parentDir.path(percentEncoded: false)) {
                try settings.encode(to: metadataURL)
            }
            return settings
        }

        let decoder = PropertyListDecoder()
        let data = try Data(contentsOf: metadataURL)
        var settings = try decoder.decode(BottleSettings.self, from: data)

        guard settings.fileVersion == BottleSettings.defaultFileVersion else {
            Logger.wineKit.warning("Invalid file version `\(settings.fileVersion)`")
            settings = BottleSettings()
            try settings.encode(to: metadataURL)
            return settings
        }

        if settings.wineConfig.wineVersion != BottleWineConfig.defaultWineVersion {
            let oldVersion = settings.wineConfig.wineVersion
            let newVersion = BottleWineConfig.defaultWineVersion
            Logger.wineKit.info(
                "Updating bottle wine version from `\(oldVersion)` to `\(newVersion)`"
            )
            settings.wineConfig.wineVersion = newVersion
            do {
                try settings.encode(to: metadataURL)
            } catch {
                let path = metadataURL.path(percentEncoded: false)
                Logger.wineKit.error(
                    "Failed to persist migrated wine version for `\(path)`: \(error)"
                )
            }
            return settings
        }

        return settings
    }

    public func encode(to metadataUrl: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        try data.write(to: metadataUrl, options: .atomic)
    }

    // swiftlint:disable:next cyclomatic_complexity
    public func environmentVariables(
        wineEnv: inout [String: String],
        graphicsBackend: GraphicsBackend? = nil,
        gptkDeployed: Bool? = nil
    ) {
        if let graphicsBackend {
            let isGPTKDeployed = gptkDeployed ?? GPTKImporter.isDeployed()
            switch graphicsBackend {
            case .d3dMetal:
                wineEnv.removeValue(forKey: "WINEDLLOVERRIDES")
                if frameGeneration {
                    wineEnv.updateValue("d3dmetal", forKey: "CX_ACTIVE_GRAPHICS_BACKEND")
                }
                if metalFX {
                    wineEnv.updateValue("1", forKey: "D3DM_ENABLE_METALFX")
                }
                if metal4Enabled {
                    wineEnv.updateValue("1", forKey: "D3DM_MTL4")
                }
                if dxrEnabled {
                    wineEnv.updateValue("1", forKey: "D3DM_SUPPORT_DXR")
                }
            case .dxmt:
                let overrides = isGPTKDeployed
                    ? "d3d10core=n,b;d3d11=n,b;d3d12=;dxgi=n,b;winemetal=b"
                    : "d3d10core=n,b;d3d11=n,b;dxgi=n,b;winemetal=b"
                wineEnv.updateValue(overrides, forKey: "WINEDLLOVERRIDES")
            case .dxvk:
                let overrides = isGPTKDeployed
                    ? "d3d10core=n,b;d3d11=n,b;d3d12=;d3d9=n,b;dxgi=n,b"
                    : "d3d10core=n,b;d3d11=n,b;d3d9=n,b;dxgi=n,b"
                wineEnv.updateValue(overrides, forKey: "WINEDLLOVERRIDES")
                wineEnv.updateValue("1", forKey: "MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION")
                if dxvkAsync {
                    wineEnv.updateValue("1", forKey: "DXVK_ASYNC")
                }
                switch dxvkHud {
                case .full:
                    wineEnv.updateValue("full", forKey: "DXVK_HUD")
                case .partial:
                    wineEnv.updateValue("devinfo,fps,frametimes", forKey: "DXVK_HUD")
                case .fps:
                    wineEnv.updateValue("fps", forKey: "DXVK_HUD")
                case .off:
                    break
                }
            case .wined3d:
                wineEnv.updateValue("d3d10core=b;d3d11=b;d3d9=b;dxgi=b", forKey: "WINEDLLOVERRIDES")
                wineEnv.updateValue("0", forKey: "WINED3DMETAL")
            }
        }

        switch enhancedSync {
        case .none:
            break
        case .esync:
            wineEnv.updateValue("1", forKey: "WINEESYNC")
        case .msync:
            wineEnv.updateValue("1", forKey: "WINEMSYNC")
            // D3DM detects ESYNC and changes behaviour accordingly
            // so we have to lie to it so that it doesn't break
            // under MSYNC. Values hardcoded in lid3dshared.dylib
            wineEnv.updateValue("1", forKey: "WINEESYNC")
        }

        if graphicsBackend != nil {
            if metalHud {
                wineEnv.updateValue("1", forKey: "MTL_HUD_ENABLED")
            }

            if metalTrace {
                wineEnv.updateValue("1", forKey: "MTL_CAPTURE_ENABLED")
                wineEnv.updateValue("1", forKey: "METAL_CAPTURE_ENABLED")
            }
        }

        if avxEnabled {
            wineEnv.updateValue("1", forKey: "ROSETTA_ADVERTISE_AVX")
        }
    }
}
