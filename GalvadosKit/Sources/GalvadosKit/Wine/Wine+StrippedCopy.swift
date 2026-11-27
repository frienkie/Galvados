//
//  Wine+StrippedCopy.swift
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

extension Wine {
    static func installStrippedCopy(at destination: URL, from source: URL) throws {
        guard carriesBuiltinMarker(source) else {
            throw WineStrippedCopyError.sourceNotBuiltinMarked(source.lastPathComponent)
        }
        if isStrippedCopy(destination, of: source) {
            return
        }
        let fileManager = FileManager.default
        fileManager.removeLegacyTemp(beside: destination)
        let temp = fileManager.uniqueTempURL(beside: destination)
        do {
            try fileManager.copyItem(at: source.resolvingSymlinksInPath(), to: temp)
            guard try fileManager.attributesOfItem(atPath: temp.path(percentEncoded: false))[.type]
                as? FileAttributeType == .typeRegular
            else {
                throw WineStrippedCopyError.sourceNotRegularFile(source.lastPathComponent)
            }
            try stripBuiltinMarker(at: temp)
            try fileManager.moveIntoPlace(temp, over: destination)
        } catch {
            try? fileManager.removeItem(at: temp)
            throw error
        }
    }
}

enum WineStrippedCopyError: LocalizedError, Equatable {
    case sourceNotBuiltinMarked(String)
    case sourceNotRegularFile(String)

    var errorDescription: String? {
        switch self {
        case let .sourceNotBuiltinMarked(name):
            "\(name) does not carry the Wine builtin marker"
        case let .sourceNotRegularFile(name):
            "\(name) is not a regular file"
        }
    }
}
