//
//  GPTKImporter+VideoProcessor.swift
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

enum GPTKVideoProcessorError: Error, Equatable {
    case malformedPE(String)
    case unexpectedExportName(String)
}

struct GPTKInterposer: Sendable {
    let shimFileName: String
    let slotName: String
    let renamedName: String
    let renamedUnixName: String
    let label: String
}

extension GPTKImporter {
    static let videoProcessorInterposer = GPTKInterposer(
        shimFileName: "d3d12shim.dll",
        slotName: "d3d12.dll",
        renamedName: "d3dmt.dll",
        renamedUnixName: "d3dmt.so",
        label: "D3D12 video processor"
    )

    static let dxgiVersionInterposer = GPTKInterposer(
        shimFileName: "dxgishim.dll",
        slotName: "dxgi.dll",
        renamedName: "dxgm.dll",
        renamedUnixName: "dxgm.so",
        label: "DXGI driver version"
    )

    static let interposers = [videoProcessorInterposer, dxgiVersionInterposer]

    static func shim(for interposer: GPTKInterposer, inLibraryFolder folder: URL) -> URL {
        folder.appending(path: "Wine").appending(path: "lib")
            .appending(path: "gptk-video").appending(path: interposer.shimFileName)
    }

    static let videoProcessorShimPath = ["lib", "gptk-video", "d3d12shim.dll"]
    static let videoDeviceDLLName = "d3dmt.dll"
    static let videoDeviceUnixName = "d3dmt.so"
    static let videoProcessorSlotName = "d3d12.dll"

    static func videoProcessorShim(inLibraryFolder folder: URL) -> URL {
        videoProcessorShimPath.reduce(folder.appending(path: "Wine")) { $0.appending(path: $1) }
    }

    static func has(_ interposer: GPTKInterposer, inLibraryFolder folder: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: shim(for: interposer, inLibraryFolder: folder).path(percentEncoded: false)
        )
    }

    static func hasVideoProcessor(inLibraryFolder folder: URL) -> Bool {
        has(videoProcessorInterposer, inLibraryFolder: folder)
    }

    static func isInstalled(_ interposer: GPTKInterposer, inLibraryFolder folder: URL) -> Bool {
        let peDir = folder.appending(path: "Wine").appending(path: "lib")
            .appending(path: "wine").appending(path: "x86_64-windows")
        return FileManager.default.contentsEqual(
            atPath: peDir.appending(path: interposer.slotName).path(percentEncoded: false),
            andPath: shim(for: interposer, inLibraryFolder: folder).path(percentEncoded: false)
        )
    }

    static func isVideoProcessorInstalled(inLibraryFolder folder: URL) -> Bool {
        isInstalled(videoProcessorInterposer, inLibraryFolder: folder)
    }

    static func install(_ interposer: GPTKInterposer, intoLibraryFolder folder: URL) throws {
        let fileManager = FileManager.default
        let shim = shim(for: interposer, inLibraryFolder: folder)
        guard has(interposer, inLibraryFolder: folder) else { return }
        guard !isInstalled(interposer, inLibraryFolder: folder) else { return }
        let version = deployedPayloadVersion(inLibraryFolder: folder)
        guard interposersSupport(payloadVersion: version) else {
            let skipped = "\(interposer.label) interposer for GPTK \(version ?? "an unreadable version")"
            logger.info("Left out the \(skipped, privacy: .public)")
            return
        }

        let wineLib = folder.appending(path: "Wine").appending(path: "lib")
        let peDir = wineLib.appending(path: "wine").appending(path: "x86_64-windows")
        let unixDir = wineLib.appending(path: "wine").appending(path: "x86_64-unix")
        let slot = peDir.appending(path: interposer.slotName)
        let renamed = peDir.appending(path: interposer.renamedName)

        guard fileManager.fileExists(atPath: slot.path(percentEncoded: false)) else { return }

        if fileManager.fileExists(atPath: renamed.path(percentEncoded: false)) {
            try fileManager.removeItem(at: renamed)
        }
        try fileManager.copyItem(at: slot, to: renamed)
        try rewriteExportName(at: renamed, from: interposer.slotName, to: interposer.renamedName)

        let link = unixDir.appending(path: interposer.renamedUnixName)
        try? fileManager.removeItem(at: link)
        try fileManager.createSymbolicLink(
            atPath: link.path(percentEncoded: false),
            withDestinationPath: unixLinkDestination
        )

        let staged = peDir.appending(path: interposer.slotName + ".staging")
        try? fileManager.removeItem(at: staged)
        try fileManager.copyItem(at: shim, to: staged)
        _ = try fileManager.replaceItemAt(slot, withItemAt: staged)
        let moved = "\(interposer.label): Apple's \(interposer.slotName) is now \(interposer.renamedName)"
        logger.info("Installed \(moved, privacy: .public)")
    }

    static func installVideoProcessor(intoLibraryFolder folder: URL) throws {
        try install(videoProcessorInterposer, intoLibraryFolder: folder)
    }

    static func remove(
        _ interposer: GPTKInterposer, fromLibraryFolder folder: URL, usingStore store: URL
    ) {
        let fileManager = FileManager.default
        let wineLib = folder.appending(path: "Wine").appending(path: "lib")
        let peDir = wineLib.appending(path: "wine").appending(path: "x86_64-windows")
        let unixDir = wineLib.appending(path: "wine").appending(path: "x86_64-unix")
        let slot = peDir.appending(path: interposer.slotName)

        if isInstalled(interposer, inLibraryFolder: folder) {
            let pristine = store.appending(path: "lib").appending(path: "wine")
                .appending(path: "x86_64-windows").appending(path: interposer.slotName)
            if let original = try? Data(contentsOf: pristine) {
                do {
                    try replaceSlot(slot, with: original)
                } catch {
                    let restoring = "Apple's \(interposer.slotName)"
                    logger.error("Restoring \(restoring, privacy: .public) failed: \(error.localizedDescription)")
                }
            }
        }
        try? fileManager.removeItem(at: peDir.appending(path: interposer.renamedName))
        try? fileManager.removeItem(at: unixDir.appending(path: interposer.renamedUnixName))
    }

    static func replaceSlot(_ slot: URL, with data: Data) throws {
        let staged = slot.deletingLastPathComponent().appending(path: slot.lastPathComponent + ".staging")
        try? FileManager.default.removeItem(at: staged)
        try data.write(to: staged)
        _ = try FileManager.default.replaceItemAt(slot, withItemAt: staged)
    }

    static func removeVideoProcessor(fromLibraryFolder folder: URL, usingStore store: URL) {
        for interposer in interposers {
            remove(interposer, fromLibraryFolder: folder, usingStore: store)
        }
    }

    // MARK: - Prefixes

    static func seedPlaceholder(
        for interposer: GPTKInterposer, inBottle bottle: URL, fromLibraryFolder folder: URL
    ) {
        let fileManager = FileManager.default
        let source = folder.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-windows").appending(path: interposer.renamedName)
        guard fileManager.fileExists(atPath: source.path(percentEncoded: false)) else { return }

        let system32 = bottle.appending(path: "drive_c").appending(path: "windows")
            .appending(path: "system32")
        guard fileManager.fileExists(atPath: system32.path(percentEncoded: false)) else { return }

        let placeholder = system32.appending(path: interposer.renamedName)
        guard !fileManager.fileExists(atPath: placeholder.path(percentEncoded: false)) else { return }
        try? fileManager.copyItem(at: source, to: placeholder)
    }

    static func seedInterposerPlaceholders(
        inBottle bottle: URL,
        fromLibraryFolder folder: URL = WhiskyWineInstaller.libraryFolder
    ) {
        for interposer in interposers {
            seedPlaceholder(for: interposer, inBottle: bottle, fromLibraryFolder: folder)
        }
    }

    static func seedVideoDevicePlaceholder(inBottle bottle: URL, fromLibraryFolder folder: URL) {
        seedPlaceholder(for: videoProcessorInterposer, inBottle: bottle, fromLibraryFolder: folder)
    }

    // MARK: - The rename

    static func rewriteExportName(at url: URL, from old: String, to new: String) throws {
        try renamingExport(in: Data(contentsOf: url), from: old, to: new).write(to: url)
    }

    static func renamingExport(in data: Data, from old: String, to new: String) throws -> Data {
        let oldBytes = Array(old.utf8), newBytes = Array(new.utf8)
        guard oldBytes.count == newBytes.count else {
            throw GPTKVideoProcessorError.malformedPE("the replacement name must be the same length")
        }

        var data = data
        let image = try PEImage(data: data)
        let nameOffset = try image.fileOffset(of: image.u32(image.exportDirectoryOffset + 12))
        guard nameOffset + oldBytes.count <= data.count else {
            throw GPTKVideoProcessorError.malformedPE("the export name runs past the end of the file")
        }

        let found = (0 ..< oldBytes.count).map { data[data.startIndex + nameOffset + $0] }
        guard found == oldBytes else {
            throw GPTKVideoProcessorError.unexpectedExportName(
                String(bytes: found, encoding: .utf8) ?? "unreadable"
            )
        }
        for (index, value) in newBytes.enumerated() {
            data[data.startIndex + nameOffset + index] = value
        }
        return data
    }
}

private struct PEImage {
    struct Section {
        let virtualAddress: Int
        let virtualSize: Int
        let rawPointer: Int
    }

    private let data: Data
    private let sections: [Section]
    let exportDirectoryOffset: Int

    init(data: Data) throws {
        self.data = data

        let peHeader = try Self.u32(data, 0x3C)
        guard try Self.u32(data, peHeader) == 0x0000_4550 else {
            throw GPTKVideoProcessorError.malformedPE("no PE signature at e_lfanew")
        }
        let sectionCount = try Self.u16(data, peHeader + 6)
        let optionalHeaderSize = try Self.u16(data, peHeader + 20)
        let optionalHeader = peHeader + 24
        let directories = try optionalHeader + (Self.u16(data, optionalHeader) == 0x20B ? 112 : 96)
        let exportDirectoryRVA = try Self.u32(data, directories)
        guard exportDirectoryRVA != 0 else {
            throw GPTKVideoProcessorError.malformedPE("no export directory")
        }

        let sectionTable = optionalHeader + optionalHeaderSize
        sections = try (0 ..< sectionCount).map { index in
            let entry = sectionTable + index * 40
            return try Section(
                virtualAddress: Self.u32(data, entry + 12),
                virtualSize: Self.u32(data, entry + 8),
                rawPointer: Self.u32(data, entry + 20)
            )
        }

        exportDirectoryOffset = try Self.fileOffset(of: exportDirectoryRVA, in: sections)
    }

    func u32(_ offset: Int) throws -> Int { try Self.u32(data, offset) }

    func fileOffset(of rva: Int) throws -> Int { try Self.fileOffset(of: rva, in: sections) }

    private static func fileOffset(of rva: Int, in sections: [Section]) throws -> Int {
        for section in sections
            where rva >= section.virtualAddress && rva < section.virtualAddress + max(section.virtualSize, 1) {
            return section.rawPointer + (rva - section.virtualAddress)
        }
        throw GPTKVideoProcessorError.malformedPE("rva \(rva) is not inside any section")
    }

    private static func byte(_ data: Data, _ offset: Int) throws -> Int {
        guard offset >= 0, offset < data.count else {
            throw GPTKVideoProcessorError.malformedPE("offset \(offset) is past the end of the file")
        }
        return Int(data[data.startIndex + offset])
    }

    private static func u16(_ data: Data, _ offset: Int) throws -> Int {
        try byte(data, offset) | (byte(data, offset + 1) << 8)
    }

    private static func u32(_ data: Data, _ offset: Int) throws -> Int {
        try u16(data, offset) | (u16(data, offset + 2) << 16)
    }
}
