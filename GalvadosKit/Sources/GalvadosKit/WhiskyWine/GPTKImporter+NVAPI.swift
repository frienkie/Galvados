//
//  GPTKImporter+NVAPI.swift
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
    static let nvapiPlaceholderSuffix = ".wine-placeholder"

    static func nvapiBridgeSource(inStore store: URL) -> URL? {
        let source = store.appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-windows").appending(path: nvapiBridgeName)
        return FileManager.default.fileExists(atPath: source.path(percentEncoded: false)) ? source : nil
    }

    static func nvapiBridgePE(inLibraryFolder folder: URL) -> URL {
        folder.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-windows").appending(path: nvapiBridgeName)
    }

    static func nvapiBridgeUnixLink(inLibraryFolder folder: URL) -> URL {
        folder.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-unix").appending(path: nvapiBridgeUnixName)
    }

    static func nvapiPlaceholderBackup(inLibraryFolder folder: URL) -> URL {
        nvapiBridgePE(inLibraryFolder: folder).appendingPathExtension(
            String(nvapiPlaceholderSuffix.dropFirst())
        )
    }

    static func isNVAPIBridgeInstalled(inLibraryFolder folder: URL, usingStore store: URL) -> Bool {
        guard let source = nvapiBridgeSource(inStore: store) else { return false }
        return FileManager.default.contentsEqual(
            atPath: nvapiBridgePE(inLibraryFolder: folder).path(percentEncoded: false),
            andPath: source.path(percentEncoded: false)
        )
    }

    static func installNVAPIBridge(intoLibraryFolder folder: URL, usingStore store: URL) throws {
        guard let source = nvapiBridgeSource(inStore: store) else { return }
        let fileManager = FileManager.default
        let destination = nvapiBridgePE(inLibraryFolder: folder)
        let backup = nvapiPlaceholderBackup(inLibraryFolder: folder)
        let link = nvapiBridgeUnixLink(inLibraryFolder: folder)

        let peNeedsUpdate = !fileManager.contentsEqual(
            atPath: destination.path(percentEncoded: false),
            andPath: source.path(percentEncoded: false)
        )
        let currentTarget = try? fileManager.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
        let linkNeedsUpdate = currentTarget != unixLinkDestination
        guard peNeedsUpdate || linkNeedsUpdate else { return }

        // 若 PE 尚未替换为 Apple NVAPI，则先备份原占位文件再覆盖；即便 PE 已存在也要继续校验/补齐 unix 软链接
        if peNeedsUpdate {
            if fileManager.fileExists(atPath: destination.path(percentEncoded: false)) {
                if !fileManager.fileExists(atPath: backup.path(percentEncoded: false)) {
                    try fileManager.copyItem(at: destination, to: backup)
                }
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
        logger.info("Installed Apple's NVAPI as \(nvapiBridgeName, privacy: .public)")
    }

    static func removeNVAPIBridge(fromLibraryFolder folder: URL, usingStore store: URL) {
        let fileManager = FileManager.default
        guard isNVAPIBridgeInstalled(inLibraryFolder: folder, usingStore: store) else { return }
        let destination = nvapiBridgePE(inLibraryFolder: folder)
        let backup = nvapiPlaceholderBackup(inLibraryFolder: folder)

        try? fileManager.removeItem(at: destination)
        if fileManager.fileExists(atPath: backup.path(percentEncoded: false)) {
            try? fileManager.moveItem(at: backup, to: destination)
        }

        let link = nvapiBridgeUnixLink(inLibraryFolder: folder)
        let target = try? fileManager.destinationOfSymbolicLink(atPath: link.path(percentEncoded: false))
        if target == unixLinkDestination {
            try? fileManager.removeItem(at: link)
        }
    }

    public static func ensureNVAPIBridgeInstalled() {
        ensureNVAPIBridgeInstalled(inLibraryFolder: WhiskyWineInstaller.libraryFolder, usingStore: storeFolder)
    }

    static func ensureNVAPIBridgeInstalled(inLibraryFolder folder: URL, usingStore store: URL) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard isDeployed(inLibraryFolder: folder),
              isStorePayloadDeployed(inLibraryFolder: folder, usingStore: store)
        else {
            return
        }

        do {
            try installNVAPIBridge(intoLibraryFolder: folder, usingStore: store)
        } catch {
            logger.error("Installing Apple's NVAPI failed: \(error.localizedDescription)")
        }
    }
}
