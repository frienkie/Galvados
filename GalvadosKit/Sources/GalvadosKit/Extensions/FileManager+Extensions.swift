//
//  FileHandle+Extensions.swift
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

extension FileManager {
    func replaceDLLs(in destinationDirectory: URL, withContentsIn sourceDirectory: URL) throws {
        let enumerator = FileManager.default.enumerator(
            at: sourceDirectory, includingPropertiesForKeys: [.isRegularFileKey])

        while let fileURL = enumerator?.nextObject() as? URL {
            guard fileURL.pathExtension.lowercased() == "dll" else { continue }
            let originalURL = destinationDirectory.appending(path: fileURL.lastPathComponent)
            try FileManager.default.replaceFile(at: originalURL, with: fileURL)
        }
    }

    func installFile(at destinationURL: URL, from sourceURL: URL) throws {
        guard fileExists(atPath: destinationURL.path(percentEncoded: false)) else {
            try copyItem(at: sourceURL, to: destinationURL)
            return
        }
        removeLegacyTemp(beside: destinationURL)
        let tempURL = uniqueTempURL(beside: destinationURL)
        do {
            try copyItem(at: sourceURL, to: tempURL)
            try moveIntoPlace(tempURL, over: destinationURL)
        } catch {
            try? removeItem(at: tempURL)
            throw error
        }
    }

    func uniqueTempURL(beside url: URL) -> URL {
        url.appendingPathExtension("whisky-tmp-\(UUID().uuidString)")
    }

    func removeLegacyTemp(beside url: URL) {
        try? removeItem(at: url.appendingPathExtension("whisky-tmp"))
    }

    func moveIntoPlace(_ tempURL: URL, over destinationURL: URL) throws {
        let status = Darwin.rename(
            tempURL.path(percentEncoded: false), destinationURL.path(percentEncoded: false)
        )
        guard status == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    func replaceFile(at originalURL: URL, with replacementURL: URL) throws {
        guard fileExists(atPath: originalURL.path(percentEncoded: false)) else { return }
        try installFileIfContentDiffers(at: originalURL, from: replacementURL)
    }

    @discardableResult
    func installFileIfContentDiffers(at destinationURL: URL, from sourceURL: URL) throws -> Bool {
        let destPath = destinationURL.path(percentEncoded: false)
        let srcPath = sourceURL.path(percentEncoded: false)
        if let destAttrs = try? attributesOfItem(atPath: destPath),
           (destAttrs[.type] as? FileAttributeType) == .typeRegular,
           let srcAttrs = try? attributesOfItem(atPath: srcPath),
           (srcAttrs[.type] as? FileAttributeType) == .typeRegular {
            let destSize = (destAttrs[.size] as? NSNumber)?.int64Value
            let srcSize = (srcAttrs[.size] as? NSNumber)?.int64Value
            if let destSize, let srcSize, destSize == srcSize {
                if let destMtime = destAttrs[.modificationDate] as? Date,
                   let srcMtime = srcAttrs[.modificationDate] as? Date,
                   destMtime == srcMtime {
                    return false
                }
                if contentsEqual(atPath: destPath, andPath: srcPath) {
                    return false
                }
            }
        }
        try installFile(at: destinationURL, from: sourceURL)
        return true
    }
}
