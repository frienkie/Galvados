//
//  Program.swift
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
import SwiftUI
import os.log

// swiftlint:disable:next todo
// TODO: Should not be unchecked!
public final class Program: ObservableObject, Equatable, Hashable, Identifiable, @unchecked Sendable {
    public let bottle: Bottle
    public let url: URL
    public let settingsURL: URL
    private let compatibilitySettingsURL: URL
    private var compatibilitySettings: ProgramCompatibilitySettings

    public var name: String {
        url.lastPathComponent
    }

    @Published public var settings: ProgramSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
        }
    }

    @Published public var enhancedCompatibilityMode: Bool {
        didSet {
            guard enhancedCompatibilityMode != oldValue else { return }
            updateCompatibilitySettings { $0.isEnabled = enhancedCompatibilityMode }
        }
    }

    @Published public var emulateModeset: Bool {
        didSet {
            guard emulateModeset != oldValue else { return }
            updateCompatibilitySettings { $0.emulateModeset = emulateModeset }
        }
    }

    @Published public var installGraphicsWrappers: Bool {
        didSet {
            guard installGraphicsWrappers != oldValue else { return }
            updateCompatibilitySettings { $0.installGraphicsWrappers = installGraphicsWrappers }
        }
    }

    @Published public var installedGraphicsWrapperFiles: [String: String] {
        didSet {
            guard installedGraphicsWrapperFiles != oldValue else { return }
            updateCompatibilitySettings { $0.installedGraphicsWrapperFiles = installedGraphicsWrapperFiles }
        }
    }

    @Published public var graphicsBackend: ProgramGraphicsBackend {
        didSet {
            guard graphicsBackend != oldValue else { return }
            updateCompatibilitySettings { $0.graphicsBackend = graphicsBackend }
        }
    }

    private func updateCompatibilitySettings(_ update: (inout ProgramCompatibilitySettings) -> Void) {
        update(&compatibilitySettings)
        do {
            try compatibilitySettings.save(to: compatibilitySettingsURL)
        } catch {
            Logger.wineKit.error("Could not save program compatibility settings: \(error.localizedDescription, privacy: .private)")
        }
    }

    @Published public var pinned: Bool {
        didSet {
            guard pinned != oldValue else { return }
            if pinned {
                if !bottle.settings.pins.contains(where: { $0.url == url }) {
                    bottle.settings.pins.append(PinnedProgram(
                        name: name.replacingOccurrences(of: ".exe", with: ""),
                        url: url
                    ))
                }
            } else {
                bottle.settings.pins.removeAll(where: { $0.url == url })
            }
        }
    }

    @Published public var isLaunching: Bool = false

    private let cachedPEFile = OSAllocatedUnfairLock<PEFile??>(initialState: nil)
    private let launchDebounce = OSAllocatedUnfairLock<(active: Bool, generation: UInt64)>(
        initialState: (false, 0)
    )

    public var peFile: PEFile? {
        if let cached = cachedPEFile.withLock({ $0 }) {
            return cached
        }
        // 在锁外执行 PE 文件磁盘解析，避免阻塞其他读取 cachedPEFile 的线程
        let loaded = try? PEFile(url: url)
        return cachedPEFile.withLock { cached in
            if let existing = cached {
                return existing
            }
            cached = .some(loaded)
            return loaded
        }
    }

    public init(url: URL, bottle: Bottle, pinned: Bool? = nil) {
        let name = url.lastPathComponent
        self.bottle = bottle
        self.url = url
        self.pinned = pinned ?? bottle.settings.pins.contains(where: { $0.url == url })

        // 按标准化完整路径哈希命名配置与兼容性文件，只计算一次 SHA256，并保留旧版文件名读取回退
        let normalizedPath = url.standardizedFileURL.path(percentEncoded: false)
        let pathIdentifier = normalizedPath.sha256Hex
        let compatibilityURL = ProgramCompatibilitySettings.fileURL(forPathHash: pathIdentifier, in: bottle.url)
        self.compatibilitySettingsURL = compatibilityURL
        let compatibility = ProgramCompatibilitySettings.load(from: compatibilityURL)
        self.compatibilitySettings = compatibility
        self.enhancedCompatibilityMode = compatibility.isEnabled
        self.emulateModeset = compatibility.emulateModeset ?? false
        self.installGraphicsWrappers = compatibility.installGraphicsWrappers ?? false
        self.installedGraphicsWrapperFiles = compatibility.installedGraphicsWrapperFiles ?? [:]
        self.graphicsBackend = compatibility.graphicsBackend ?? .auto

        let settingsFolder = bottle.url.appending(path: "Program Settings")
        let settingsUrl = settingsFolder.appending(path: pathIdentifier).appendingPathExtension("plist")
        let legacySettingsUrl = settingsFolder.appending(path: name).appendingPathExtension("plist")
        self.settingsURL = settingsUrl

        let sourceURL: URL?
        if FileManager.default.fileExists(atPath: settingsUrl.path(percentEncoded: false)) {
            sourceURL = settingsUrl
        } else if FileManager.default.fileExists(atPath: legacySettingsUrl.path(percentEncoded: false)) {
            sourceURL = legacySettingsUrl
        } else {
            sourceURL = nil
        }

        if let sourceURL {
            do {
                self.settings = try ProgramSettings.decode(from: sourceURL)
            } catch {
                Logger.wineKit.error("Failed to load settings for `\(name)`: \(error)")
                self.settings = ProgramSettings()
            }
        } else {
            self.settings = ProgramSettings()
        }
    }

    func beginLaunchDebounce() -> UInt64? {
        launchDebounce.withLock { state in
            guard !state.active else { return nil }
            state.active = true
            state.generation &+= 1
            return state.generation
        }
    }

    @discardableResult
    func endLaunchDebounce(generation: UInt64) -> Bool {
        launchDebounce.withLock { state in
            guard state.generation == generation else { return false }
            state.active = false
            return true
        }
    }

    public func generateEnvironment() -> [String: String] {
        var environment = settings.environment
        if settings.locale != .auto {
            let localeID = settings.locale.localeIdentifier
            environment["LC_ALL"] = localeID
            environment["LANG"] = localeID
        }
        return environment
    }

    /// Save the settings to file
    private func saveSettings() {
        do {
            let settingsFolder = settingsURL.deletingLastPathComponent()
            if !FileManager.default.fileExists(atPath: settingsFolder.path(percentEncoded: false)) {
                try FileManager.default.createDirectory(at: settingsFolder, withIntermediateDirectories: true)
            }
            try settings.encode(to: settingsURL)
        } catch {
            Logger.wineKit.error("Failed to save settings for `\(self.name)`: \(error)")
        }
    }

    // MARK: - Equatable

    public static func == (lhs: Program, rhs: Program) -> Bool {
        return lhs.url == rhs.url
    }

    // MARK: - Hashable

    public func hash(into hasher: inout Hasher) {
        return hasher.combine(url)
    }

    // MARK: - Identifiable

    public var id: URL {
        self.url
    }
}
