//
//  WineD3DSource.swift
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

/// Where Wine's own 64-bit copy of a Direct3D DLL can be read from right now.
enum WineD3DSource: Equatable, Sendable {
    case libWine(URL)
    case originals(URL)
    case unavailable(Reason)

    enum Reason: Equatable, Sendable {
        case missingFile
        case staleOriginals(found: String?, expected: String?)
        case notBuiltinMarked
        case handPlacedPayload
        case unsupportedDLL(String)
    }

    var url: URL? {
        switch self {
        case let .libWine(url), let .originals(url):
            url
        case .unavailable:
            nil
        }
    }

    private static let gptkReplacedDLLs: Set<String> = ["d3d11.dll", "dxgi.dll"]
    private static let wineOnlyDLLs: Set<String> = ["d3d10core.dll"]

    static func resolve(
        _ dllName: String,
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder,
        store: URL = GPTKImporter.storeFolder
    ) -> WineD3DSource {
        var name = dllName.lowercased()
        if !name.hasSuffix(".dll") {
            name += ".dll"
        }
        let libWine = libraryFolder.appending(path: "Wine").appending(path: "lib")
            .appending(path: "wine").appending(path: "x86_64-windows").appending(path: name)

        if wineOnlyDLLs.contains(name) {
            return checked(.libWine(libWine))
        }
        guard gptkReplacedDLLs.contains(name) else {
            return .unavailable(.unsupportedDLL(name))
        }

        let payloadDeployed = GPTKImporter.isDeployed(inLibraryFolder: libraryFolder)
        let slotIsStoreForwarder = GPTKImporter.isGPTKForwarder(libWine, matching: store.appending(path: "lib"))
        if !payloadDeployed, !slotIsStoreForwarder {
            let fromLibWine = checked(.libWine(libWine))
            guard case .libWine = fromLibWine else {
                return fromLibWine
            }
            if importsWined3d(libWine) {
                return fromLibWine
            }
        }

        let fromOriginals = resolveOriginal(name, libraryFolder: libraryFolder, store: store)
        if case .unavailable = fromOriginals,
           GPTKImporter.holdsHandPlacedPayload(inLibraryFolder: libraryFolder, usingStore: store) {
            return .unavailable(.handPlacedPayload)
        }
        return fromOriginals
    }

    private static func resolveOriginal(_ name: String, libraryFolder: URL, store: URL) -> WineD3DSource {
        let original = store.appending(path: "originals").appending(path: name)
        guard exists(original) else {
            return .unavailable(.missingFile)
        }
        let found = GPTKImporter.originalsRecord(inStore: store)?.runtimeVersion
        let expected = GPTKImporter.runtimeVersionStamp(inLibraryFolder: libraryFolder)
        guard let found, let expected, found == expected else {
            return .unavailable(.staleOriginals(found: found, expected: expected))
        }
        return checked(.originals(original))
    }

    private static func checked(_ source: WineD3DSource) -> WineD3DSource {
        guard let url = source.url else {
            return source
        }
        guard exists(url) else {
            return .unavailable(.missingFile)
        }
        guard Wine.carriesBuiltinMarker(url) else {
            return .unavailable(.notBuiltinMarked)
        }
        return source
    }

    static func importsWined3d(_ url: URL) -> Bool {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return false }
        return data.range(of: wined3dImportName) != nil
    }

    private static let wined3dImportName = Data("wined3d.dll".utf8)

    private static func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path(percentEncoded: false))
    }
}

extension WineD3DSource.Reason: CustomStringConvertible {
    var description: String {
        switch self {
        case .missingFile:
            "the file is missing"
        case let .staleOriginals(found, expected):
            "originals are stamped for \(found ?? "no engine"), the installed engine is \(expected ?? "unknown")"
        case .notBuiltinMarked:
            "the file does not carry the Wine builtin marker"
        case .handPlacedPayload:
            "a hand-placed GPTK payload with no current backup"
        case let .unsupportedDLL(name):
            "\(name) is not resolved"
        }
    }
}
