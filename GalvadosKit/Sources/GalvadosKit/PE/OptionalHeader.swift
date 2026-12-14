//
//  PortableExecutable+OptionalHeader.swift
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
    /// Optional Header
    /// 
    /// https://learn.microsoft.com/en-us/windows/win32/debug/pe-format#optional-header-image-only
    public struct OptionalHeader: Hashable, Equatable, Sendable {
        // Standard Fields

        public let magic: Magic
        public let majorLinkerVersion: UInt8
        public let minorLinkerVersion: UInt8
        public let sizeOfCode: UInt32
        public let sizeOfInitializedData: UInt32
        public let sizeOfUninitializedData: UInt32
        public let addressOfEntryPoint: UInt32
        public let baseOfCode: UInt32
        public let baseOfData: UInt32?

        // Windows-Specific Fields

        public let imageBase: UInt64
        public let sectionAlignment: UInt32
        public let fileAlignment: UInt32
        public let majorOperatingSystemVersion: UInt16
        public let minorOperatingSystemVersion: UInt16
        public let majorImageVersion: UInt16
        public let minorImageVersion: UInt16
        public let majorSubsystemVersion: UInt16
        public let minorSubsystemVersion: UInt16
        public let win32VersionValue: UInt32
        public let sizeOfImage: UInt32
        public let sizeOfHeaders: UInt32
        public let checkSum: UInt32
        public let subsystem: UInt16
        public let dllCharacteristics: UInt16
        public let sizeOfStackReserve: UInt64
        public let sizeOfStackCommit: UInt64
        public let sizeOfHeapReserve: UInt64
        public let sizeOfHeapCommit: UInt64
        public let loaderFlags: UInt32
        public let numberOfRvaAndSizes: UInt32

        init(data: Data) {
            let rawMagic = data.readLE(UInt16.self, at: 0) ?? 0
            let magic = Magic(rawValue: rawMagic) ?? .unknown
            self.magic = magic
            self.majorLinkerVersion = data.readLE(UInt8.self, at: 2) ?? 0
            self.minorLinkerVersion = data.readLE(UInt8.self, at: 3) ?? 0
            self.sizeOfCode = data.readLE(UInt32.self, at: 4) ?? 0
            self.sizeOfInitializedData = data.readLE(UInt32.self, at: 8) ?? 0
            self.sizeOfUninitializedData = data.readLE(UInt32.self, at: 12) ?? 0
            self.addressOfEntryPoint = data.readLE(UInt32.self, at: 16) ?? 0
            self.baseOfCode = data.readLE(UInt32.self, at: 20) ?? 0

            switch magic {
            case .pe32Plus:
                // PE32+ 不包含 BaseOfData，紧随 BaseOfCode 之后是 8 字节 ImageBase
                self.baseOfData = nil
                self.imageBase = data.readLE(UInt64.self, at: 24) ?? 0
            default:
                self.baseOfData = data.readLE(UInt32.self, at: 24) ?? 0
                self.imageBase = UInt64(data.readLE(UInt32.self, at: 28) ?? 0)
            }

            self.sectionAlignment = data.readLE(UInt32.self, at: 32) ?? 0
            self.fileAlignment = data.readLE(UInt32.self, at: 36) ?? 0
            self.majorOperatingSystemVersion = data.readLE(UInt16.self, at: 40) ?? 0
            self.minorOperatingSystemVersion = data.readLE(UInt16.self, at: 42) ?? 0
            self.majorImageVersion = data.readLE(UInt16.self, at: 44) ?? 0
            self.minorImageVersion = data.readLE(UInt16.self, at: 46) ?? 0
            self.majorSubsystemVersion = data.readLE(UInt16.self, at: 48) ?? 0
            self.minorSubsystemVersion = data.readLE(UInt16.self, at: 50) ?? 0
            self.win32VersionValue = data.readLE(UInt32.self, at: 52) ?? 0
            self.sizeOfImage = data.readLE(UInt32.self, at: 56) ?? 0
            self.sizeOfHeaders = data.readLE(UInt32.self, at: 60) ?? 0
            self.checkSum = data.readLE(UInt32.self, at: 64) ?? 0
            self.subsystem = data.readLE(UInt16.self, at: 68) ?? 0
            self.dllCharacteristics = data.readLE(UInt16.self, at: 70) ?? 0

            let tailOffset: Int
            if magic == .pe32Plus {
                // PE32+ 规范中栈和堆预留/提交字段均为 8 字节
                self.sizeOfStackReserve = data.readLE(UInt64.self, at: 72) ?? 0
                self.sizeOfStackCommit = data.readLE(UInt64.self, at: 80) ?? 0
                self.sizeOfHeapReserve = data.readLE(UInt64.self, at: 88) ?? 0
                self.sizeOfHeapCommit = data.readLE(UInt64.self, at: 96) ?? 0
                tailOffset = 104
            } else {
                self.sizeOfStackReserve = UInt64(data.readLE(UInt32.self, at: 72) ?? 0)
                self.sizeOfStackCommit = UInt64(data.readLE(UInt32.self, at: 76) ?? 0)
                self.sizeOfHeapReserve = UInt64(data.readLE(UInt32.self, at: 80) ?? 0)
                self.sizeOfHeapCommit = UInt64(data.readLE(UInt32.self, at: 84) ?? 0)
                tailOffset = 88
            }
            self.loaderFlags = data.readLE(UInt32.self, at: tailOffset) ?? 0
            self.numberOfRvaAndSizes = data.readLE(UInt32.self, at: tailOffset + 4) ?? 0
        }
    }
}
