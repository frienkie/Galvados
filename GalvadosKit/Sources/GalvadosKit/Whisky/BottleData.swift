//
//  BottleData.swift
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
import os.log
import SemanticVersion

/// The paths-only shape written as a fallback when the full registry can't be
/// encoded. Recognized on read so a file in this shape is salvaged instead of
/// being treated as corrupt and wiped.
private struct BottleDataMinimal: Codable {
    var paths: [URL]
}

public struct BottleData: Codable {
    private enum CodingKeys: String, CodingKey {
        case fileVersion
        case paths
        case sharedAppDataURL
    }

    public static let containerDir = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library")
        .appending(path: "Containers")
        .appending(path: Bundle.galvadosBundleIdentifier)

    public static let bottleEntriesDir = containerDir
        .appending(path: "BottleVM")
        .appendingPathExtension("plist")

    public static let defaultBottleDir = containerDir
        .appending(path: "Bottles")

    public static let defaultSharedAppDataDir = containerDir
        .appending(path: "AppData")

    private static let cachedSharedAppDataLock = OSAllocatedUnfairLock<URL?>(initialState: nil)

    public static var sharedAppDataDir: URL {
        if let cached = cachedSharedAppDataLock.withLock({ $0 }) {
            return cached
        }
        let resolved: URL
        if let data = try? Data(contentsOf: bottleEntriesDir),
           let decoded = try? PropertyListDecoder().decode(BottleData.self, from: data),
           let customURL = decoded.sharedAppDataURL {
            resolved = customURL
        } else {
            resolved = defaultSharedAppDataDir
        }
        cachedSharedAppDataLock.withLock { $0 = resolved }
        return resolved
    }

    public static func setCachedSharedAppDataDir(_ url: URL?) {
        cachedSharedAppDataLock.withLock { $0 = url ?? defaultSharedAppDataDir }
    }

    static let currentVersion = SemanticVersion(1, 0, 0)

    private var fileVersion: SemanticVersion

    /// The registry file this instance reads and writes. Defaults to
    /// ``bottleEntriesDir``; injectable so tests can run against a temp
    /// directory instead of the user's real registry. Never persisted.
    var entriesFile: URL = BottleData.bottleEntriesDir

    /// Non-nil when ``init()`` found an existing registry file it couldn't read
    /// and moved it aside instead of overwriting it, so the UI can tell the
    /// user where their old bottle list went. Never persisted.
    public private(set) var corruptRegistryBackupURL: URL?

    public var paths: [URL] = [] {
        didSet {
            encode()
        }
    }

    /// Custom macOS host directory shared across all bottles for `C:/users/<user>/AppData`.
    public var sharedAppDataURL: URL? {
        didSet {
            if entriesFile == Self.bottleEntriesDir {
                Self.setCachedSharedAppDataDir(effectiveSharedAppDataDir)
            }
            encode()
        }
    }

    public var effectiveSharedAppDataDir: URL {
        sharedAppDataURL ?? Self.defaultSharedAppDataDir
    }

    public init() {
        self.init(entriesFile: Self.bottleEntriesDir)
    }

    /// Reads or creates the registry at `entriesFile`. Factored out of
    /// ``init()`` so it can be tested against a temp directory.
    init(entriesFile: URL) {
        self.entriesFile = entriesFile
        fileVersion = Self.currentVersion

        if !decode() {
            encode()
        }
        if entriesFile == Self.bottleEntriesDir {
            Self.setCachedSharedAppDataDir(effectiveSharedAppDataDir)
        }
    }

    private init(
        fileVersion: SemanticVersion,
        paths: [URL],
        sharedAppDataURL: URL?,
        corruptRegistryBackupURL: URL?,
        entriesFile: URL
    ) {
        self.fileVersion = fileVersion
        self.paths = paths
        self.sharedAppDataURL = sharedAppDataURL
        self.corruptRegistryBackupURL = corruptRegistryBackupURL
        self.entriesFile = entriesFile
    }

    public mutating func loadBottles() -> [Bottle] {
        var bottles: [Bottle] = []

        for path in paths {
            let bottleMetadata = path
                .appending(path: "Metadata")
                .appendingPathExtension("plist")
                .path(percentEncoded: false)

            if FileManager.default.fileExists(atPath: bottleMetadata) {
                bottles.append(Bottle(bottleUrl: path, isAvailable: true))
            } else {
                bottles.append(Bottle(bottleUrl: path))
            }
        }

        return bottles
    }

    /// Appends a bottle path to the registry and verifies the entries file on
    /// disk actually contains it afterwards, so a failed save can't silently
    /// drop the bottle on the next launch.
    ///
    /// - Returns: `true` when the path is durably persisted.
    public mutating func registerBottlePath(_ url: URL) -> Bool {
        if !paths.contains(url) {
            paths.append(url) // didSet persists via encode()
        }
        return persistedPaths()?.contains(url) ?? false
    }

    /// Reads the bottle paths back from the entries file, accepting both the
    /// full and the minimal (fallback) encodings.
    private func persistedPaths() -> [URL]? {
        guard let data = try? Data(contentsOf: entriesFile) else { return nil }
        let decoder = PropertyListDecoder()
        if let full = try? decoder.decode(BottleData.self, from: data) {
            return full.paths
        }
        if let minimal = try? decoder.decode(BottleDataMinimal.self, from: data) {
            return minimal.paths
        }
        return nil
    }

    /// Rebuilds self at the current version, carrying `entriesFile` over
    /// explicitly: it's excluded from Codable, so a decoded value always holds
    /// the production default and must never supply it.
    private func replacement(
        paths: [URL],
        sharedAppDataURL: URL? = nil,
        corruptRegistryBackupURL: URL? = nil
    ) -> BottleData {
        BottleData(
            fileVersion: Self.currentVersion,
            paths: paths,
            sharedAppDataURL: sharedAppDataURL ?? self.sharedAppDataURL,
            corruptRegistryBackupURL: corruptRegistryBackupURL,
            entriesFile: entriesFile
        )
    }

    @discardableResult
    private mutating func decode() -> Bool {
        let decoder = PropertyListDecoder()
        let data: Data
        do {
            data = try Data(contentsOf: entriesFile)
        } catch {
            // Missing entries file: first run, start with an empty registry.
            Logger.wineKit.error("Failed to read BottleData: \(error)")
            return false
        }
        do {
            let decoded = try decoder.decode(BottleData.self, from: data)
            if decoded.fileVersion != Self.currentVersion {
                Logger.wineKit.warning(
                    "Invalid file version \(decoded.fileVersion), expected \(Self.currentVersion)"
                )
                // Keep the registered paths; init() re-encodes them in the
                // current format instead of discarding them.
                self = replacement(paths: decoded.paths, sharedAppDataURL: decoded.sharedAppDataURL)
                return false
            }
            self = replacement(paths: decoded.paths, sharedAppDataURL: decoded.sharedAppDataURL)
            return true
        } catch {
            Logger.wineKit.error("Failed to decode BottleData: \(error)")
        }
        // The full decode failed on an existing file. Salvage the paths-only
        // shape before treating it as corrupt.
        if let minimal = try? decoder.decode(BottleDataMinimal.self, from: data) {
            Logger.wineKit.warning("Recovered \(minimal.paths.count) bottle path(s) from minimal registry")
            self = replacement(paths: minimal.paths, sharedAppDataURL: nil)
            return false
        }
        // Truly unreadable: move the file aside so the fresh registry written
        // by init() doesn't destroy the user's bottle list.
        self = replacement(
            paths: [],
            sharedAppDataURL: nil,
            corruptRegistryBackupURL: Self.backUpCorruptRegistry(at: entriesFile)
        )
        return false
    }

    /// Moves an unreadable registry file aside, returning the backup location.
    private static func backUpCorruptRegistry(at file: URL) -> URL? {
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: file.path(percentEncoded: false)) else {
            return nil
        }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let name = file.deletingPathExtension().lastPathComponent
        let backupURL = file
            .deletingLastPathComponent()
            .appending(path: "\(name).corrupt-\(formatter.string(from: Date())).plist")
        do {
            try fileManager.moveItem(at: file, to: backupURL)
            Logger.wineKit.warning("Moved unreadable bottle registry to \(backupURL.path(percentEncoded: false))")
            return backupURL
        } catch {
            Logger.wineKit.error("Failed to back up unreadable bottle registry: \(error)")
            return nil
        }
    }

    @discardableResult
    private func encode() -> Bool {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml

        do {
            try FileManager.default.createDirectory(
                at: entriesFile.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let data = try encoder.encode(self)
            try data.write(to: entriesFile, options: .atomic)
            return true
        } catch {
            Logger.wineKit.error("Failed to encode BottleData: \(error)")
            return false
        }
    }
}
