//
//  ResourceDirectoryTable.swift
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

/// This data structure should be considered the heading of a table,
/// because the table actually consists of directory entries
///
/// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#resource-directory-table
public struct ResourceDirectoryTable: Hashable, Equatable {
    public let characteristics: UInt32
    public let timeDateStamp: Date
    public let version: SemanticVersion
    public let numberOfNameEntries: UInt16
    public let numberOfIdEntries: UInt16

    public let subtables: [ResourceDirectoryTable]
    public let entries: [ResourceDataEntry]

    /// Read the Resource Directory Table
    /// 
    /// - Parameters:
    ///   - fileHandle: The file handle to read the data from.
    ///   - pointerToRawData: The offset to the Resource Directory Table in the file handle.
    ///   - types: Only read entrys of the given types. Only applies to the root table. Defaults to `nil`.
    init(handle: FileHandle, pointerToRawData: UInt64, types: [ResourceType]?) {
        var visited: Set<UInt64> = []
        self.init(
            handle: handle,
            pointerToRawData: pointerToRawData,
            offset: 0,
            types: types,
            depth: 0,
            visitedOffsets: &visited
        )
    }

    init(
        handle: FileHandle,
        pointerToRawData: UInt64,
        offset initialOffset: UInt64,
        types: [ResourceType]? = nil,
        depth: Int = 0,
        visitedOffsets: inout Set<UInt64>
    ) {
        let offsetKey = pointerToRawData + initialOffset
        // PE 资源树最多 3 层（Type -> Name/ID -> Language），并防止畸形/带环偏移无限递归
        guard depth <= 4, visitedOffsets.insert(offsetKey).inserted else {
            self.characteristics = 0
            self.timeDateStamp = Date(timeIntervalSince1970: 0)
            self.version = SemanticVersion(0, 0, 0)
            self.numberOfNameEntries = 0
            self.numberOfIdEntries = 0
            self.subtables = []
            self.entries = []
            return
        }

        let header = handle.readBytes(atOffset: offsetKey, count: 16) ?? Data()
        self.characteristics = header.readLE(UInt32.self, at: 0) ?? 0
        let timeDateStamp = header.readLE(UInt32.self, at: 4) ?? 0
        self.timeDateStamp = Date(timeIntervalSince1970: TimeInterval(timeDateStamp))
        let majorVersion = header.readLE(UInt16.self, at: 8) ?? 0
        let minorVersion = header.readLE(UInt16.self, at: 10) ?? 0
        self.version = SemanticVersion(Int(majorVersion), Int(minorVersion), 0)
        let numberOfNameEntries = header.readLE(UInt16.self, at: 12) ?? 0
        self.numberOfNameEntries = numberOfNameEntries
        let numberOfIdEntries = header.readLE(UInt16.self, at: 14) ?? 0
        self.numberOfIdEntries = numberOfIdEntries

        var subtables: [ResourceDirectoryTable] = []
        var entries: [ResourceDataEntry] = []

        let entryStart = offsetKey + 16
        // 根表按标准 ResourceType ID 过滤时直接跳过命名条目区域，避免无用磁盘 I/O
        if types == nil && numberOfNameEntries > 0 {
            let nameReadCount = min(Int(numberOfNameEntries), 4096) * 8
            if let nameData = handle.readBytes(atOffset: entryStart, count: nameReadCount) {
                let parsedCount = nameData.count / 8
                for idx in 0..<parsedCount {
                    let directoryEntry = ResourceDirectoryEntry.ID(data: nameData, offset: idx * 8)
                    if directoryEntry.isDirectory {
                        let subtable = ResourceDirectoryTable(
                            handle: handle,
                            pointerToRawData: pointerToRawData,
                            offset: UInt64(directoryEntry.offset),
                            depth: depth + 1,
                            visitedOffsets: &visitedOffsets
                        )
                        subtables.append(subtable)
                    } else if let entry = ResourceDataEntry(
                        handle: handle,
                        offset: pointerToRawData + UInt64(directoryEntry.offset)
                    ) {
                        entries.append(entry)
                    }
                }
            }
        }

        let idEntryStart = entryStart + UInt64(numberOfNameEntries) * 8
        if numberOfIdEntries > 0 {
            let idReadCount = min(Int(numberOfIdEntries), 4096) * 8
            if let idData = handle.readBytes(atOffset: idEntryStart, count: idReadCount) {
                let parsedCount = idData.count / 8
                for idx in 0..<parsedCount {
                    let directoryEntry = ResourceDirectoryEntry.ID(data: idData, offset: idx * 8)
                    if let types {
                        guard types.contains(directoryEntry.type) else {
                            continue
                        }
                    }

                    if directoryEntry.isDirectory {
                        let subtable = ResourceDirectoryTable(
                            handle: handle,
                            pointerToRawData: pointerToRawData,
                            offset: UInt64(directoryEntry.offset),
                            depth: depth + 1,
                            visitedOffsets: &visitedOffsets
                        )
                        subtables.append(subtable)
                    } else if let entry = ResourceDataEntry(
                        handle: handle,
                        offset: pointerToRawData + UInt64(directoryEntry.offset)
                    ) {
                        entries.append(entry)
                    }
                }
            }
        }

        self.subtables = subtables
        self.entries = entries
    }

    /// Access all entries from this table and all its subtables
    public var allEntries: [ResourceDataEntry] {
        var entries = self.entries
        for subtable in subtables {
            entries.append(contentsOf: subtable.allEntries)
        }
        return entries
    }
}
