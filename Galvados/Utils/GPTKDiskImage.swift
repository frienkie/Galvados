//
//  GPTKDiskImage.swift
//  Whisky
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
import GalvadosKit

/// Mounts Apple's GPTK disk images long enough to import their payload.
enum GPTKDiskImage {
    struct ResolvedPayload {
        let libRoot: URL
        let mounts: [URL]
    }

    enum DiskImageError: LocalizedError {
        case attachFailed(String)
        case appWithoutPayload(String)

        var errorDescription: String? {
            switch self {
            case let .attachFailed(detail):
                String(localized: "gptk.error.attachFailed") + " " + detail
            case let .appWithoutPayload(name):
                String(localized: "gptk.error.appWithoutPayload \(name)")
            }
        }
    }

    static func resolvePayload(at url: URL) throws -> ResolvedPayload {
        if let lib = GPTKImporter.locatePayload(under: url) {
            return ResolvedPayload(libRoot: lib, mounts: [])
        }

        let isDiskImage = url.pathExtension.lowercased() == "dmg"
        let isApp = url.pathExtension.lowercased() == "app"
        guard isDiskImage || isApp else {
            throw GPTKImportError.payloadNotFound
        }

        var mounts: [URL] = []
        do {
            let searchRoots: [URL]
            if isDiskImage {
                let outer = try attach(url)
                mounts.append(outer)
                if let lib = GPTKImporter.locatePayload(under: outer) {
                    return ResolvedPayload(libRoot: lib, mounts: mounts)
                }
                searchRoots = [outer]
            } else {
                let contents = url.appending(path: "Contents")
                searchRoots = [
                    contents.appending(path: "Resources"),
                    contents.appending(path: "SharedSupport")
                ]
            }

            if let lib = attachFirstNestedPayload(in: searchRoots, mounts: &mounts) {
                return ResolvedPayload(libRoot: lib, mounts: mounts)
            }
            if isApp {
                throw DiskImageError.appWithoutPayload(url.deletingPathExtension().lastPathComponent)
            }
            throw GPTKImportError.payloadNotFound
        } catch {
            for mount in mounts.reversed() {
                detach(mount)
            }
            throw error
        }
    }

    private static func attachFirstNestedPayload(in roots: [URL], mounts: inout [URL]) -> URL? {
        for root in roots {
            let contents = (try? FileManager.default.contentsOfDirectory(
                at: root, includingPropertiesForKeys: nil
            )) ?? []
            for nested in contents where nested.pathExtension.lowercased() == "dmg" {
                guard let inner = try? attach(nested) else { continue }
                mounts.append(inner)
                if let lib = GPTKImporter.locatePayload(under: inner) {
                    return lib
                }
            }
        }
        return nil
    }

    static func attach(_ image: URL) throws -> URL {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = [
            "attach", "-readonly", "-nobrowse", "-plist", image.path(percentEncoded: false)
        ]
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = Pipe()
        try process.run()
        let data = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus == 0,
              let plist = try? PropertyListSerialization.propertyList(
                  from: data, format: nil
              ) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]],
              let mountPoint = entities.compactMap({ $0["mount-point"] as? String }).first
        else {
            throw DiskImageError.attachFailed(image.lastPathComponent)
        }
        return URL(filePath: mountPoint)
    }

    static func detach(_ mountPoint: URL) {
        let process = Process()
        process.executableURL = URL(filePath: "/usr/bin/hdiutil")
        process.arguments = ["detach", mountPoint.path(percentEncoded: false)]
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        try? process.run()
        process.waitUntilExit()
    }
}
