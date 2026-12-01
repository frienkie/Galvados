//
//  ShellLink.swift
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

public struct ShellLinkHeader {
    public static func getProgram(url: URL, handle: FileHandle, bottle: Bottle) -> Program? {
        defer { try? handle.close() }
        var offset: UInt64 = 0
        let headerSize = handle.extract(UInt32.self) ?? 0
        // Move past headerSize and linkCLSID
        offset += 4 + 16
        let rawLinkFlags = handle.extract(UInt32.self, offset: offset) ?? 0
        let linkFlags = LinkFlags(rawValue: rawLinkFlags)

        offset = UInt64(headerSize)
        if linkFlags.contains(.hasLinkTargetIDList) {
            // We don't need this section so just get the size, and skip ahead
            offset += UInt64(handle.extract(UInt16.self, offset: offset) ?? 0) + 2
        }

        if linkFlags.contains(.hasLinkInfo) {
            let linkInfo = LinkInfo(handle: handle,
                                    bottle: bottle,
                                    offset: &offset)
            return linkInfo.program
        } else {
            return nil
        }
    }
}

public struct LinkFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    static let hasLinkTargetIDList = LinkFlags(rawValue: 1 << 0)
    static let hasLinkInfo = LinkFlags(rawValue: 1 << 1)
}

public struct LinkInfo: Hashable {
    public var linkInfoFlags: LinkInfoFlags
    public var program: Program?

    public init(handle: FileHandle, bottle: Bottle, offset: inout UInt64) {
        let startOfSection = offset

        let linkInfoSize = handle.extract(UInt32.self, offset: offset) ?? 0

        offset += 4
        let linkInfoHeaderSize = handle.extract(UInt32.self, offset: offset) ?? 0

        offset += 4
        let rawLinkInfoFlags = handle.extract(UInt32.self, offset: offset) ?? 0
        linkInfoFlags = LinkInfoFlags(rawValue: rawLinkInfoFlags)

        if linkInfoFlags.contains(.volumeIDAndLocalBasePath) {
            if linkInfoHeaderSize >= 0x00000024 {
                offset += 20
                let localBasePathOffsetUnicode = handle.extract(UInt32.self, offset: offset) ?? 0
                let localPathOffset = startOfSection + UInt64(localBasePathOffsetUnicode)

                program = getProgram(handle: handle,
                                     offset: localPathOffset,
                                     bottle: bottle,
                                     unicode: true)
            } else {
                offset += 8
                let localBasePathOffset = handle.extract(UInt32.self, offset: offset) ?? 0
                let localPathOffset = startOfSection + UInt64(localBasePathOffset)

                program = getProgram(handle: handle,
                                     offset: localPathOffset,
                                     bottle: bottle,
                                     unicode: false)
            }
        }

        offset = startOfSection + UInt64(linkInfoSize)
    }

    func getProgram(handle: FileHandle, offset: UInt64, bottle: Bottle, unicode: Bool) -> Program? {
        do {
            try handle.seek(toOffset: offset)
            guard let pathData = try handle.readToEnd(), !pathData.isEmpty else { return nil }
            let rawString: String?
            if unicode {
                // UTF-16LE 以双字节 0x0000 结尾，不能按单字节 0x00 截断
                var endIndex = pathData.startIndex
                while endIndex + 1 < pathData.endIndex {
                    if pathData[endIndex] == 0 && pathData[endIndex + 1] == 0 {
                        break
                    }
                    endIndex += 2
                }
                rawString = String(data: pathData[pathData.startIndex..<endIndex], encoding: .utf16LittleEndian)
            } else {
                let endIndex = pathData.firstIndex(of: 0) ?? pathData.endIndex
                let slice = pathData[pathData.startIndex..<endIndex]
                rawString = String(data: slice, encoding: .windowsCP1252) ?? String(data: slice, encoding: .utf8)
            }
            guard var string = rawString, !string.isEmpty else { return nil }
            string.replace("\\", with: "/")
            if string.prefix(2).caseInsensitiveCompare("C:") == .orderedSame {
                let driveC = bottle.url.appending(path: "drive_c", directoryHint: .isDirectory)
                    .path(percentEncoded: false)
                let cleanDriveC = driveC.hasSuffix("/") ? String(driveC.dropLast()) : driveC
                string = cleanDriveC + String(string.dropFirst(2))
            }
            let url = URL(filePath: string)
            return Program(url: url, bottle: bottle)
        } catch {
            return nil
        }
    }
}

public struct LinkInfoFlags: OptionSet, Hashable, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) {
        self.rawValue = rawValue
    }

    static let volumeIDAndLocalBasePath = LinkInfoFlags(rawValue: 1 << 0)
}
