//
//  ProgramSettings.swift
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

import CryptoKit
import Foundation

public enum Locales: String, Codable, CaseIterable, Equatable, Sendable {
    case auto = ""
    case german = "de_DE.UTF-8"
    case english = "en_US"
    case spanish = "es_ES.UTF-8"
    case french = "fr_FR.UTF-8"
    case italian = "it_IT.UTF-8"
    case japanese = "ja_JP.UTF-8"
    case korean = "ko_KR.UTF-8"
    case russian = "ru_RU.UTF-8"
    case ukranian = "uk_UA.UTF-8"
    case thai = "th_TH.UTF-8"
    case chineseSimplified = "zh_CN.UTF-8"
    case chineseTraditional = "zh_TW.UTF-8"

    /// Valid macOS UTF-8 locale identifier for `LC_ALL` / `LANG`.
    public var localeIdentifier: String {
        switch self {
        case .auto:
            return ""
        case .english:
            return "en_US.UTF-8"
        default:
            return rawValue
        }
    }

    // swiftlint:disable:next cyclomatic_complexity
    public func pretty() -> String {
        switch self {
        case .auto:
            return String(localized: "locale.auto")
        case .german:
            return "Deutsch"
        case .english:
            return "English"
        case .spanish:
            return "Español"
        case .french:
            return "Français"
        case .italian:
            return "Italiano"
        case .japanese:
            return "日本語"
        case .korean:
            return "한국어"
        case .russian:
            return "Русский"
        case .ukranian:
            return "Українська"
        case .thai:
            return "ไทย"
        case .chineseSimplified:
            return "简体中文"
        case .chineseTraditional:
            return "繁體中文"
        }
    }
}

public struct ProgramSettings: Codable, Equatable {
    public var locale: Locales = .auto
    public var environment: [String: String] = [:]
    public var arguments: String = ""

    static func decode(from settingsURL: URL) throws -> ProgramSettings {
        let data = try Data(contentsOf: settingsURL)
        return try PropertyListDecoder().decode(ProgramSettings.self, from: data)
    }

    func encode(to settingsURL: URL) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        let data = try encoder.encode(self)
        try data.write(to: settingsURL, options: .atomic)
    }
}

/// Stored separately so executables with the same name do not share this opt-in.
struct ProgramCompatibilitySettings: Codable {
    var isEnabled = false
    // Optional to preserve compatibility with existing opt-in property lists.
    var emulateModeset: Bool?
    // Optional so disabling installation remains compatible with old property lists.
    var installGraphicsWrappers: Bool?
    // Tracks only files created by Galvados; legacy/manual files are never included.
    var installedGraphicsWrapperFiles: [String: String]?
    // 按游戏独立存储的图形渲染后端；为 nil 时按程序自动检测最佳后端
    var graphicsBackend: ProgramGraphicsBackend?

    private enum CodingKeys: String, CodingKey {
        case isEnabled, emulateModeset, installGraphicsWrappers, installedGraphicsWrapperFiles, graphicsBackend
    }

    init(isEnabled: Bool = false, emulateModeset: Bool? = nil, installGraphicsWrappers: Bool? = false,
         installedGraphicsWrapperFiles: [String: String]? = nil,
         graphicsBackend: ProgramGraphicsBackend? = nil) {
        self.isEnabled = isEnabled
        self.emulateModeset = emulateModeset
        self.installGraphicsWrappers = installGraphicsWrappers
        self.installedGraphicsWrapperFiles = installedGraphicsWrapperFiles
        self.graphicsBackend = graphicsBackend
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isEnabled = try container.decodeIfPresent(Bool.self, forKey: .isEnabled) ?? false
        emulateModeset = try container.decodeIfPresent(Bool.self, forKey: .emulateModeset)
        installGraphicsWrappers = try container.decodeIfPresent(Bool.self, forKey: .installGraphicsWrappers) ?? false
        installedGraphicsWrapperFiles = try container.decodeIfPresent([String: String].self, forKey: .installedGraphicsWrapperFiles)
        graphicsBackend = try container.decodeIfPresent(ProgramGraphicsBackend.self, forKey: .graphicsBackend)
    }

    static func load(for executableURL: URL, in bottleURL: URL) -> Self {
        load(from: fileURL(for: executableURL, in: bottleURL))
    }

    static func load(from url: URL) -> Self {
        guard let data = try? Data(contentsOf: url),
              let settings = try? PropertyListDecoder().decode(Self.self, from: data) else { return Self() }
        return settings
    }

    static func isEnabled(for executableURL: URL, in bottleURL: URL) -> Bool {
        load(for: executableURL, in: bottleURL).isEnabled
    }

    func save(for executableURL: URL, in bottleURL: URL) throws {
        try save(to: Self.fileURL(for: executableURL, in: bottleURL))
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try PropertyListEncoder().encode(self).write(to: url, options: .atomic)
    }

    static func modesetReceiptURL(for executableURL: URL, in bottleURL: URL) -> URL {
        // Wine's AppDefaults are keyed by basename, even though Galvados's opt-in is per path.
        let identifier = executableURL.lastPathComponent.lowercased().sha256Hex
        return bottleURL.appending(path: "Program Compatibility").appending(path: identifier)
            .appendingPathExtension("modeset")
    }

    static func fileURL(forPathHash identifier: String, in bottleURL: URL) -> URL {
        bottleURL.appending(path: "Program Compatibility")
            .appending(path: identifier).appendingPathExtension("plist")
    }

    private static func fileURL(for executableURL: URL, in bottleURL: URL) -> URL {
        let identifier = executableURL.standardizedFileURL.path(percentEncoded: false).sha256Hex
        return fileURL(forPathHash: identifier, in: bottleURL)
    }
}
