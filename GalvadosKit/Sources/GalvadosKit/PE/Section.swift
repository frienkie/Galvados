//
//  PortableExecutable+Section.swift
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

extension PEFile {
    /// Section Table (Section Headers)
    ///
    /// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#section-table-section-headers
    public struct Section: Hashable, Equatable, Sendable {
        public let name: String
        public let virtualSize: UInt32
        public let virtualAddress: UInt32
        public let sizeOfRawData: UInt32
        public let pointerToRawData: UInt32
        public let pointerToRelocations: UInt32
        public let pointerToLinenumbers: UInt32
        public let numberOfRelocations: UInt16
        public let numberOfLineNumbers: UInt16
        public let characteristics: UInt32

        init?(data: Data, offset: Int) {
            guard offset + 8 <= data.count else { return nil }
            let start = data.startIndex.advanced(by: offset)
            let nameSlice = data[start..<start.advanced(by: 8)]
            let rawName = String(data: nameSlice, encoding: .utf8) ?? String()
            self.name = rawName.replacingOccurrences(of: "\0", with: "")

            self.virtualSize = data.readLE(UInt32.self, at: offset + 8) ?? 0
            self.virtualAddress = data.readLE(UInt32.self, at: offset + 12) ?? 0
            self.sizeOfRawData = data.readLE(UInt32.self, at: offset + 16) ?? 0
            self.pointerToRawData = data.readLE(UInt32.self, at: offset + 20) ?? 0
            self.pointerToRelocations = data.readLE(UInt32.self, at: offset + 24) ?? 0
            self.pointerToLinenumbers = data.readLE(UInt32.self, at: offset + 28) ?? 0
            self.numberOfRelocations = data.readLE(UInt16.self, at: offset + 32) ?? 0
            self.numberOfLineNumbers = data.readLE(UInt16.self, at: offset + 34) ?? 0
            self.characteristics = data.readLE(UInt32.self, at: offset + 36) ?? 0
        }
    }
}
