//
//  Bottle.swift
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
import SwiftUI
import os.log

/// 游戏库中的单个游戏条目，关联容器、钉选记录与可执行程序
public struct PinnedEntry: Identifiable, Hashable, @unchecked Sendable {
    public let bottle: Bottle
    public let pin: PinnedProgram
    public let program: Program

    public var id: String {
        "\(bottle.url.path(percentEncoded: false))//\(program.url.path(percentEncoded: false))"
    }

    public init(bottle: Bottle, pin: PinnedProgram, program: Program) {
        self.bottle = bottle
        self.pin = pin
        self.program = program
    }
}

// swiftlint:disable:next todo
// TODO: Should not be unchecked!
public final class Bottle: ObservableObject, Equatable, Hashable, Identifiable, Comparable, @unchecked Sendable {
    public let url: URL
    private let metadataURL: URL
    @Published public var settings: BottleSettings {
        didSet {
            guard settings != oldValue else { return }
            saveSettings()
        }
    }
    @Published public var programs: [Program] = []
    @Published public var inFlight: Bool = false
    @Published public var isAvailable: Bool = false

    /// 封面本地缓存目录
    public var coversFolderURL: URL {
        url.appending(path: "MetadataCovers")
    }

    /// 返回钉选程序对应的本地缓存封面候选路径（不访问文件系统）
    public func localCoverCandidateURL(for pin: PinnedProgram) -> URL? {
        guard let fileName = pin.metadata?.localCoverFileName, !fileName.isEmpty else {
            return nil
        }
        return coversFolderURL.appending(path: fileName)
    }

    /// 返回钉选程序对应的本地缓存封面 URL（若文件存在）
    public func localCoverURL(for pin: PinnedProgram) -> URL? {
        guard let coverURL = localCoverCandidateURL(for: pin),
              FileManager.default.fileExists(atPath: coverURL.path(percentEncoded: false)) else {
            return nil
        }
        return coverURL
    }

    /// 批量更新容器设置，仅在内容变化时同步写盘一次
    public func updateSettings(_ mutate: (inout BottleSettings) -> Void) {
        var updated = settings
        mutate(&updated)
        if updated != settings {
            settings = updated
        }
    }

    /// 更新指定程序路径对应的钉选名称与游戏元数据
    public func updatePin(at programURL: URL, name: String, metadata: GameMetadata?) {
        guard let index = settings.pins.firstIndex(where: { $0.url == programURL }) else {
            return
        }
        updateSettings { updated in
            updated.pins[index].name = name
            updated.pins[index].metadata = metadata
        }
    }

    /// All pins with their associated programs
    public var pinnedPrograms: [PinnedEntry] {
        let programsByURL = Dictionary(programs.map { ($0.url, $0) }, uniquingKeysWith: { first, _ in first })
        return settings.pins.compactMap { pin in
            guard let url = pin.url, let program = programsByURL[url] else { return nil }
            return PinnedEntry(bottle: self, pin: pin, program: program)
        }
    }

    public init(bottleUrl: URL, inFlight: Bool = false, isAvailable: Bool = false, loadPrograms: Bool = true) {
        let metadataURL = bottleUrl.appending(path: "Metadata").appendingPathExtension("plist")
        self.url = bottleUrl
        self.inFlight = inFlight
        self.isAvailable = isAvailable
        self.metadataURL = metadataURL

        var loadedSettings: BottleSettings
        if inFlight && !FileManager.default.fileExists(atPath: metadataURL.path(percentEncoded: false)) {
            loadedSettings = BottleSettings()
        } else {
            do {
                loadedSettings = try BottleSettings.decode(from: metadataURL)
            } catch {
                Logger.wineKit.error(
                  "Failed to load settings for bottle `\(metadataURL.path(percentEncoded: false))`: \(error)"
                )
                loadedSettings = BottleSettings()
            }
        }

        if loadPrograms {
            // Get rid of duplicates and pins that reference removed files
            var found: Set<URL> = []
            let originalPinCount = loadedSettings.pins.count
            loadedSettings.pins = loadedSettings.pins.filter { pin in
                guard let url = pin.url else { return false }
                guard !found.contains(url) else { return false }
                found.insert(url)
                let urlPath = url.path(percentEncoded: false)
                let volume: URL?
                do {
                    volume = try url.resourceValues(forKeys: [.volumeURLKey]).volume ?? nil
                } catch {
                    volume = nil
                }
                let legallyRemoved = pin.removable && volume == nil
                return FileManager.default.fileExists(atPath: urlPath) || legallyRemoved
            }

            self._settings = Published(initialValue: loadedSettings)
            if isAvailable && !inFlight && loadedSettings.pins.count != originalPinCount {
                saveSettings()
            }

            self.programs = loadedSettings.pins
                .compactMap(\.url)
                .map { Program(url: $0, bottle: self, pinned: true) }
        } else {
            self._settings = Published(initialValue: loadedSettings)
            self.programs = []
        }
    }

    /// Encode and save the bottle settings
    private func saveSettings() {
        do {
            try settings.encode(to: self.metadataURL)
        } catch {
            Logger.wineKit.error(
                "Failed to encode settings for bottle `\(self.metadataURL.path(percentEncoded: false))`: \(error)"
            )
        }
    }

    // MARK: - Equatable

    public static func == (lhs: Bottle, rhs: Bottle) -> Bool {
        // Compare object identity so SwiftUI views (e.g. BottleView) re-evaluate
        // when loadBottles() replaces an in-flight placeholder with a loaded Bottle
        // at the same URL.
        return lhs === rhs
    }

    // MARK: - Hashable

    public func hash(into hasher: inout Hasher) {
        return hasher.combine(ObjectIdentifier(self))
    }

    // MARK: - Identifiable

    public var id: URL {
        self.url
    }

    // MARK: - Comparable

    public static func < (lhs: Bottle, rhs: Bottle) -> Bool {
        lhs.settings.name.lowercased() < rhs.settings.name.lowercased()
    }
}

public extension Sequence where Iterator.Element == Program {
    /// Filter all pinned programs
    var pinned: [Program] {
        return self.filter({ $0.pinned })
    }

    /// Filter all unpinned programs
    var unpinned: [Program] {
        return self.filter({ !$0.pinned })
    }
}
