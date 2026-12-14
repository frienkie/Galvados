//
//  PortableExecutable.swift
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
import AppKit

public struct PEError: Error {
    public let message: String

    static let invalidPEFile = PEError(message: "Invalid PE file")
}

public enum Architecture: Hashable {
    case x32
    case x64
    case unknown

    public func toString() -> String? {
        switch self {
        case .x32:
            return "32-bit"
        case .x64:
            return "64-bit"
        default:
            return nil
        }
    }
}

/// Microsoft Portable Executable
///
/// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format
public struct PEFile: Hashable, Equatable, Sendable {
    /// URL to the file
    public let url: URL
    let peOffset: UInt32
    /// COFF File Header (Object and Image)
    public let coffFileHeader: COFFFileHeader
    /// The Optional Header
    public let optionalHeader: OptionalHeader?
    /// The Section Table (Section Headers)
    public let sections: [Section]

    public init(url: URL) throws {
        self.url = url
        let fileHandle = try FileHandle(forReadingFrom: url)
        defer {
            try? fileHandle.close()
        }

        // (0x3C) Pointer to PE Header
        guard let peOffset = fileHandle.extract(UInt32.self, offset: 0x3C) else {
            throw PEError.invalidPEFile
        }
        self.peOffset = peOffset

        // 一次性读取 PE 签名（4B）与 COFF 头（20B）
        guard let coffData = fileHandle.readBytes(atOffset: UInt64(peOffset), count: 24),
              coffData.count == 24,
              coffData.readLE(UInt32.self, at: 0)?.bigEndian == 0x50450000 else {
            throw PEError.invalidPEFile
        }

        let coffFileHeader = COFFFileHeader(data: coffData, offset: 4)
        self.coffFileHeader = coffFileHeader

        let optSize = Int(coffFileHeader.sizeOfOptionalHeader)
        let secCount = min(Int(coffFileHeader.numberOfSections), 4096)
        let trailingSize = optSize + secCount * 40
        let trailingData = trailingSize > 0
            ? (fileHandle.readBytes(atOffset: UInt64(peOffset) + 24, count: trailingSize) ?? Data())
            : Data()

        if optSize > 0 {
            self.optionalHeader = OptionalHeader(data: trailingData.prefix(optSize))
        } else {
            self.optionalHeader = nil
        }

        var sections: [Section] = []
        sections.reserveCapacity(secCount)
        for index in 0..<secCount {
            if let section = Section(data: trailingData, offset: optSize + index * 40) {
                sections.append(section)
            }
        }
        self.sections = sections
    }

    /// The ``Architecture`` of the executable
    public var architecture: Architecture {
        switch optionalHeader?.magic {
        case .pe32:
            return .x32
        case .pe32Plus:
            return .x64
        default:
            return .unknown
        }
    }

    /// Read the resource section
    /// 
    /// - Parameters:
    ///   - handle: The `FileHandle` to read the resource table section from.
    ///   - types: Only read entrys of the given types. Only applies to the root table.
    /// - Returns: The resource table section
    private func rsrc(handle: FileHandle, types: [ResourceType]) -> ResourceDirectoryTable? {
        if let resourceSection = sections.first(where: { $0.name == ".rsrc" }) {
            return ResourceDirectoryTable(
                handle: handle,
                pointerToRawData: UInt64(resourceSection.pointerToRawData),
                types: types
            )
        } else {
            return nil
        }
    }

    /// The best icon for this executable
    /// - Returns: An `NSImage` if there is a renderable icon in the resource directory table
    public func bestIcon() -> NSImage? {
        guard let handle = try? FileHandle(forReadingFrom: url) else {
            return nil
        }
        defer {
            try? handle.close()
        }

        guard let rsrc = rsrc(handle: handle, types: [.icon]) else { return nil }

        // 先一次性读取每个图标项前 40 字节头并按分辨率降序排列，同时保留解析结果避免二次读盘
        let candidates: [(entry: ResourceDataEntry, offset: UInt64, dimension: Int, bitmapInfo: BitmapInfoHeader)] =
            rsrc.allEntries.compactMap { entry in
                guard let offset = entry.resolveRVA(sections: sections) else { return nil }
                let fileOffset = UInt64(offset)
                guard let headerData = handle.readBytes(atOffset: fileOffset, count: 40),
                      !headerData.isEmpty else {
                    return nil
                }
                let bitmapInfo = BitmapInfoHeader(data: headerData)
                if bitmapInfo.size != 40 {
                    let pngDimension = Self.parsePNGIconDimension(from: headerData)
                    return (entry, fileOffset, pngDimension ?? 256, bitmapInfo)
                } else if bitmapInfo.colorFormat != .unknown, bitmapInfo.width > 0 {
                    return (entry, fileOffset, Int(bitmapInfo.width), bitmapInfo)
                }
                return nil
            }.sorted { $0.dimension > $1.dimension }

        for candidate in candidates {
            let bitmapInfo = candidate.bitmapInfo
            if bitmapInfo.size != 40 {
                do {
                    try handle.seek(toOffset: candidate.offset)
                    if let iconData = try handle.read(upToCount: Int(candidate.entry.size)),
                       let rep = NSBitmapImageRep(data: iconData) {
                        let image = NSImage(size: rep.size)
                        image.addRepresentation(rep)
                        if image.isValid {
                            return image
                        }
                    }
                } catch {
                    continue
                }
            } else if bitmapInfo.colorFormat != .unknown,
                      let image = bitmapInfo.renderBitmap(
                          handle: handle,
                          offset: candidate.offset + UInt64(bitmapInfo.size)
                      ),
                      image.isValid {
                return image
            }
        }

        return nil
    }

    private static func parsePNGIconDimension(from header: Data) -> Int? {
        guard header.count >= 24 else { return nil }
        let pngSignature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        guard Array(header.prefix(8)) == pngSignature else { return nil }
        let idx = header.startIndex + 16
        let width = (UInt32(header[idx]) << 24)
            | (UInt32(header[idx + 1]) << 16)
            | (UInt32(header[idx + 2]) << 8)
            | UInt32(header[idx + 3])
        return Int(width)
    }

    /// 提取 PE 文件中 VS_VERSIONINFO 的字符串信息（如 ProductName、FileDescription）
    public func versionInfoStrings() -> [String: String] {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [:] }
        defer { try? handle.close() }

        guard let rsrc = rsrc(handle: handle, types: [.version]),
              let entry = rsrc.allEntries.first,
              entry.size > 0,
              entry.size <= 262_144,
              let offset = entry.resolveRVA(sections: sections) else {
            return [:]
        }

        do {
            try handle.seek(toOffset: UInt64(offset))
            guard let data = try handle.read(upToCount: Int(entry.size)), data.count >= 6 else {
                return [:]
            }
            var result: [String: String] = [:]
            Self.parseVersionNode(data: data, offset: 0, limit: data.count, depth: 0, into: &result)
            return result
        } catch {
            return [:]
        }
    }

    private static func parseVersionNode(
        data: Data,
        offset: Int,
        limit: Int,
        depth: Int,
        into result: inout [String: String]
    ) {
        guard depth <= 6, offset >= 0, offset + 6 <= limit else { return }
        let wLength = Int(readUInt16LE(data, at: offset))
        let wValueLength = Int(readUInt16LE(data, at: offset + 2))
        let wType = readUInt16LE(data, at: offset + 4)
        let nodeEnd = min(offset + wLength, limit)
        guard wLength >= 6, nodeEnd > offset + 6 else { return }

        let (key, keyEndOffset) = readUTF16ZString(data, from: offset + 6, limit: nodeEnd)
        let valueStart = (keyEndOffset + 3) & ~3

        if (key == "ProductName" || key == "FileDescription") && wType == 1 && wValueLength > 0 {
            let valueByteLimit = min(valueStart + wValueLength * 2, nodeEnd)
            if valueStart < valueByteLimit {
                let (value, _) = readUTF16ZString(data, from: valueStart, limit: valueByteLimit)
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { result[key] = trimmed }
            }
            return
        }

        let valueByteCount = wType == 1 ? wValueLength * 2 : wValueLength
        var childOffset = (min(valueStart + valueByteCount, nodeEnd) + 3) & ~3
        if wValueLength == 0 {
            childOffset = valueStart
        }

        while childOffset + 6 <= nodeEnd {
            let childLength = Int(readUInt16LE(data, at: childOffset))
            guard childLength >= 6 else { break }
            parseVersionNode(data: data, offset: childOffset, limit: nodeEnd, depth: depth + 1, into: &result)
            let nextOffset = (childOffset + childLength + 3) & ~3
            guard nextOffset > childOffset else { break }
            childOffset = nextOffset
        }
    }

    private static func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        guard offset >= 0, offset + 1 < data.count else { return 0 }
        return UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private static func readUTF16ZString(_ data: Data, from offset: Int, limit: Int) -> (String, Int) {
        var units: [UInt16] = []
        var cursor = offset
        while cursor + 1 < limit {
            let unit = readUInt16LE(data, at: cursor)
            cursor += 2
            if unit == 0 { break }
            units.append(unit)
        }
        return (String(decoding: units, as: UTF16.self), cursor)
    }
}
