//
//  GPTKImporter+MetalFX.swift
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
import os.log

extension GPTKImporter {
    static let metalFXBridgeSourceName = "nvngx-on-metalfx.dll"
    static let metalFXBridgeName = "nvngx.dll"
    static let metalFXBridgeUnixName = "nvngx.so"

    static func metalFXBridgeSource(inStore store: URL) -> URL? {
        let source = store.appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-windows").appending(path: metalFXBridgeSourceName)
        return FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) ? source : nil
    }

    static func isMetalFXBridgeInstalled(inLibraryFolder folder: URL, usingStore store: URL) -> Bool {
        guard let source = metalFXBridgeSource(inStore: store) else { return false }
        return FileManager.default.contentsEqual(
            atPath: metalFXBridgePE(inLibraryFolder: folder).path(percentEncoded: false),
            andPath: source.path(percentEncoded: false)
        )
    }

    static func metalFXBridgePE(inLibraryFolder folder: URL) -> URL {
        folder.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-windows").appending(path: metalFXBridgeName)
    }

    static func metalFXBridgeUnixLink(inLibraryFolder folder: URL) -> URL {
        folder.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-unix").appending(path: metalFXBridgeUnixName)
    }

    static func installMetalFXBridge(intoLibraryFolder folder: URL, usingStore store: URL) throws {
        guard let source = metalFXBridgeSource(inStore: store) else { return }
        let fileManager = FileManager.default
        let destination = metalFXBridgePE(inLibraryFolder: folder)
        let link = metalFXBridgeUnixLink(inLibraryFolder: folder)

        let peNeedsUpdate = !fileManager.contentsEqual(
            atPath: destination.path(percentEncoded: false),
            andPath: source.path(percentEncoded: false)
        )
        let currentTarget = try? fileManager.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
        let linkNeedsUpdate = currentTarget != unixLinkDestination
        guard peNeedsUpdate || linkNeedsUpdate else { return }

        if peNeedsUpdate {
            if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.copyItem(at: source, to: destination)
        }

        if linkNeedsUpdate {
            try fileManager.createDirectory(
                at: link.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? fileManager.removeItem(at: link)
            try fileManager.createSymbolicLink(
                atPath: link.path(percentEncoded: false),
                withDestinationPath: unixLinkDestination
            )
        }
        logger.info("Installed the MetalFX bridge as \(metalFXBridgeName, privacy: .public)")
    }

    static func removeMetalFXBridge(fromLibraryFolder folder: URL, usingStore store: URL) {
        let fileManager = FileManager.default
        guard isMetalFXBridgeInstalled(inLibraryFolder: folder, usingStore: store) else { return }
        try? fileManager.removeItem(at: metalFXBridgePE(inLibraryFolder: folder))

        let link = metalFXBridgeUnixLink(inLibraryFolder: folder)
        let target = try? fileManager.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
        if target == unixLinkDestination {
            try? fileManager.removeItem(at: link)
        }
    }

    // MARK: - Prefixes

    static func seedMetalFXBridgePlaceholder(inBottle bottle: URL, fromLibraryFolder folder: URL) {
        let fileManager = FileManager.default
        let source = metalFXBridgePE(inLibraryFolder: folder)
        guard fileManager.fileExists(atPath: source.path(percentEncoded: false)) else { return }

        let system32 = bottle.appending(path: "drive_c").appending(path: "windows")
            .appending(path: "system32")
        guard fileManager.fileExists(atPath: system32.path(percentEncoded: false)) else { return }

        let placeholder = system32.appending(path: metalFXBridgeName)
        guard !fileManager.fileExists(atPath: placeholder.path(percentEncoded: false)) else { return }
        try? fileManager.copyItem(at: source, to: placeholder)
    }

    static func clearMetalFXBridgePlaceholder(inBottle bottle: URL) {
        let placeholder = bottle.appending(path: "drive_c").appending(path: "windows")
            .appending(path: "system32").appending(path: metalFXBridgeName)
        guard FileManager.default.fileExists(atPath: placeholder.path(percentEncoded: false)) else { return }
        // 仅清理带 Wine builtin 标记的占位文件，避免误删用户手动放入的未签/无 marker 原生 DLL
        guard Wine.carriesBuiltinMarker(placeholder) else { return }
        try? FileManager.default.removeItem(at: placeholder)
    }

    public static func ensureMetalFXBridgeInstalled() {
        ensureMetalFXBridgeInstalled(inLibraryFolder: WhiskyWineInstaller.libraryFolder, usingStore: storeFolder)
    }

    static func ensureMetalFXBridgeInstalled(inLibraryFolder folder: URL, usingStore store: URL) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard isDeployed(inLibraryFolder: folder),
              isStorePayloadDeployed(inLibraryFolder: folder, usingStore: store)
        else {
            return
        }

        do {
            try installMetalFXBridge(intoLibraryFolder: folder, usingStore: store)
        } catch {
            logger.error("Installing the MetalFX bridge failed: \(error.localizedDescription)")
        }
    }
}
