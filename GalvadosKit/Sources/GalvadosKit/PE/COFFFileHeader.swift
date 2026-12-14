//
//  PortableExecutable+COFFFileHeader.swift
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
    /// COFF File Header (Object and Image)
    ///
    /// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#coff-file-header-object-and-image
    public struct COFFFileHeader: Hashable, Equatable, Sendable {
        public let machine: UInt16
        public let numberOfSections: UInt16
        public let timeDateStamp: Date
        public let pointerToSymbolTable: UInt32
        public let numberOfSymbols: UInt32
        public let sizeOfOptionalHeader: UInt16
        public let characteristics: UInt16

        init(data: Data, offset: Int = 0) {
            self.machine = data.readLE(UInt16.self, at: offset) ?? 0
            self.numberOfSections = data.readLE(UInt16.self, at: offset + 2) ?? 0
            let timeDateStamp = data.readLE(UInt32.self, at: offset + 4) ?? 0
            self.timeDateStamp = Date(timeIntervalSince1970: TimeInterval(timeDateStamp))
            self.pointerToSymbolTable = data.readLE(UInt32.self, at: offset + 8) ?? 0
            self.numberOfSymbols = data.readLE(UInt32.self, at: offset + 12) ?? 0
            self.sizeOfOptionalHeader = data.readLE(UInt16.self, at: offset + 16) ?? 0
            self.characteristics = data.readLE(UInt16.self, at: offset + 18) ?? 0
        }
    }
}
