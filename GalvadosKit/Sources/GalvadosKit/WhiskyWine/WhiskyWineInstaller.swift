//
//  WhiskyWineInstaller.swift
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

/// Errors thrown by ``WhiskyWineInstaller/install(from:)`` and ``WhiskyWineInstaller/installFromBundle()``.
public enum WhiskyWineInstallError: LocalizedError, Equatable {
    /// The runtime tarball was not found at the expected path.
    case tarballNotFound
    /// The tarball was extracted but did not contain a usable WhiskyWine runtime.
    case invalidRuntime

    public var errorDescription: String? {
        switch self {
        case .tarballNotFound:
            return String(localized: "setup.whiskywine.error.tarballMissing")
        case .invalidRuntime:
            return String(localized: "setup.whiskywine.error.invalidRuntime")
        }
    }
}

public class WhiskyWineInstaller {
    /// The Wine runtime version bundled with the app (CodeWeavers CrossOver 26.3 Wine 11.19, engine v4.8.5).
    public static let bundledVersion = SemanticVersion(4, 8, 5)

    /// URL to the WhiskyWine tarball bundled inside the app's Resources directory.
    public static var bundledTarballURL: URL? {
        Bundle.main.url(forResource: "Libraries", withExtension: "tar.xz")
            ?? Bundle.main.url(forResource: "Libraries", withExtension: "tar.gz")
    }

    /// The Galvados application folder
    public static let applicationFolder = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
        )[0].appending(path: Bundle.galvadosBundleIdentifier)

    /// The folder of all the library files
    public static let libraryFolder = applicationFolder.appending(path: "Libraries")

    /// URL to the installed `wine` `bin` directory
    public static let binFolder: URL = libraryFolder.appending(path: "Wine").appending(path: "bin")

    public static func isWhiskyWineInstalled() -> Bool {
        let wineBinary = binFolder.appending(path: "wine64").path(percentEncoded: false)
        return whiskyWineVersion() != nil && FileManager.default.isExecutableFile(atPath: wineBinary)
    }

    /// Checks whether Apple's D3DMetal payload is deployed in the active runtime.
    public static func isD3DMetalInstalled() -> Bool {
        isD3DMetalPresent(inLibraryFolder: libraryFolder)
    }

    static func isD3DMetalPresent(inLibraryFolder folder: URL) -> Bool {
        GPTKImporter.isDeployed(inLibraryFolder: folder)
    }

    /// Installs the WhiskyWine runtime from the tarball bundled in the app,
    /// replacing any existing installation.
    public static func installFromBundle() throws {
        guard let bundledTarball = bundledTarballURL else {
            throw WhiskyWineInstallError.tarballNotFound
        }
        try install(tarball: bundledTarball, into: applicationFolder)
    }

    /// Installs the WhiskyWine runtime from a tarball URL, replacing any
    /// existing installation.
    public static func install(from: URL) throws {
        try install(tarball: from, into: applicationFolder)
        // Only remove external/temporary tarballs; never delete a bundled resource.
        let bundlePath = Bundle.main.bundleURL.standardizedFileURL.path
        let sourcePath = from.standardizedFileURL.path
        if !sourcePath.hasPrefix(bundlePath) {
            try? FileManager.default.removeItem(at: from)
        }
    }

    /// Extracts a WhiskyWine tarball into `destination`, replacing any existing
    /// `Libraries` directory.
    static func install(tarball: URL, into destination: URL) throws {
        guard FileManager.default.fileExists(atPath: tarball.path(percentEncoded: false)) else {
            throw WhiskyWineInstallError.tarballNotFound
        }

        let fileManager = FileManager.default
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)

        // 先解压到同磁盘临时目录并完成完整性校验，避免压缩包损坏时提前误删可用运行时
        let stagingRoot = destination.appending(path: ".libraries-staging-\(UUID().uuidString)")
        try fileManager.createDirectory(at: stagingRoot, withIntermediateDirectories: true)
        defer { try? fileManager.removeItem(at: stagingRoot) }

        try Tar.untar(tarBall: tarball, toURL: stagingRoot)

        let stagedLibrary = stagingRoot.appending(path: "Libraries")
        let stagedVersionPlist = stagedLibrary.appending(path: "WhiskyWineVersion").appendingPathExtension("plist")
        let stagedWine = stagedLibrary.appending(path: "Wine").appending(path: "bin").appending(path: "wine64")
        guard fileManager.fileExists(atPath: stagedVersionPlist.path(percentEncoded: false)),
              fileManager.isExecutableFile(atPath: stagedWine.path(percentEncoded: false)) else {
            throw WhiskyWineInstallError.invalidRuntime
        }

        let library = destination.appending(path: "Libraries")
        let backup = destination.appending(path: ".libraries-backup-\(UUID().uuidString)")
        var movedOldToBackup = false
        if fileManager.fileExists(atPath: library.path(percentEncoded: false)) {
            stopRunningWineProcesses(under: library)
            try fileManager.moveItem(at: library, to: backup)
            movedOldToBackup = true
        }

        do {
            try fileManager.moveItem(at: stagedLibrary, to: library)
            if movedOldToBackup {
                try? fileManager.removeItem(at: backup)
            }
        } catch {
            if movedOldToBackup,
               !fileManager.fileExists(atPath: library.path(percentEncoded: false)) {
                try? fileManager.moveItem(at: backup, to: library)
            }
            throw error
        }

        // Install default CN/JP/EN system font links into the runtime's global fonts folder.
        WineBottleProvisioning.resetCaches()
        WineWinMMBridge.resetCache()
        WineBottleProvisioning.provisionRuntimeFonts(
            wineFontsFolder: library.appending(path: "Wine").appending(path: "share")
                .appending(path: "wine").appending(path: "fonts")
        )

        // Re-deploy any previously imported GPTK payload if this runtime supports it.
        GPTKImporter.redeployAfterRuntimeInstall(intoLibraryFolder: library, inApplicationFolder: destination)
    }

    private static func stopRunningWineProcesses(under libraryFolder: URL = libraryFolder) {
        Wine.terminateRuntimeProcessesSynchronously(
            under: libraryFolder,
            graceInterval: 0,
            sigtermTimeout: 0.35
        )
    }

    public static func uninstall() {
        stopRunningWineProcesses(under: libraryFolder)
        do {
            if FileManager.default.fileExists(atPath: libraryFolder.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: libraryFolder)
            }
        } catch {
            print("Failed to uninstall WhiskyWine: \(error)")
        }
        WineBottleProvisioning.resetCaches()
        WineWinMMBridge.resetCache()
    }

    public static func shouldUpdateWhiskyWine() async -> (Bool, SemanticVersion) {
        if let localVersion = whiskyWineVersion(), localVersion < bundledVersion {
            return (true, bundledVersion)
        }
        return (false, SemanticVersion(0, 0, 0))
    }

    public static func whiskyWineVersion() -> SemanticVersion? {
        whiskyWineInfo()?.version
    }

    public static func whiskyWineInfo() -> WhiskyWineVersion? {
        let versionPlist = libraryFolder
            .appending(path: "WhiskyWineVersion")
            .appendingPathExtension("plist")
        return whiskyWineInfo(at: versionPlist)
    }

    public static func whiskyWineInfo(at url: URL) -> WhiskyWineVersion? {
        do {
            let decoder = PropertyListDecoder()
            let data = try Data(contentsOf: url)
            return try decoder.decode(WhiskyWineVersion.self, from: data)
        } catch {
            print(error)
            return nil
        }
    }
}

public struct WhiskyWineVersion: Codable, Sendable {
    private struct RawVersion: Codable {
        var major: Int
        var minor: Int
        var patch: Int
        var preRelease: String?
        var build: String?
    }

    public var version: SemanticVersion
    public var dxvkVersion: String?
    public var dxmtVersion: String?
    public var gptkCapable: Bool?

    enum CodingKeys: String, CodingKey {
        case version
        case dxvkVersion
        case dxmtVersion
        case gptkCapable
    }

    public init(
        version: SemanticVersion = SemanticVersion(1, 0, 0),
        dxvkVersion: String? = nil,
        dxmtVersion: String? = nil,
        gptkCapable: Bool? = nil
    ) {
        self.version = version
        self.dxvkVersion = dxvkVersion
        self.dxmtVersion = dxmtVersion
        self.gptkCapable = gptkCapable
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let raw = try container.decode(RawVersion.self, forKey: .version)
        self.version = SemanticVersion(
            raw.major,
            raw.minor,
            raw.patch,
            raw.preRelease ?? "",
            raw.build ?? ""
        )
        self.dxvkVersion = try container.decodeIfPresent(String.self, forKey: .dxvkVersion)
        self.dxmtVersion = try container.decodeIfPresent(String.self, forKey: .dxmtVersion)
        self.gptkCapable = try container.decodeIfPresent(Bool.self, forKey: .gptkCapable)
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        let raw = RawVersion(
            major: version.major,
            minor: version.minor,
            patch: version.patch,
            preRelease: version.preRelease.isEmpty ? nil : version.preRelease,
            build: version.build.isEmpty ? nil : version.build
        )
        try container.encode(raw, forKey: .version)
        try container.encodeIfPresent(dxvkVersion, forKey: .dxvkVersion)
        try container.encodeIfPresent(dxmtVersion, forKey: .dxmtVersion)
        try container.encodeIfPresent(gptkCapable, forKey: .gptkCapable)
    }
}
