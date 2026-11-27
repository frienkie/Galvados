//
//  D3DMetalReadiness.swift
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

/// Whether the D3DMetal backend can be used, and if not, which of its two
/// requirements is missing.
public enum D3DMetalReadiness: Equatable, Sendable, CaseIterable {
    /// D3DMetal is in the runtime and can be selected.
    case available
    /// The installed engine can run D3DMetal, but no payload is imported.
    case payloadMissing
    /// The payload is imported and the installed engine can run it, but it is
    /// not in the runtime yet.
    case payloadNotDeployed
    /// The payload is imported, but the installed engine cannot run it.
    case engineNotCapable
    /// No payload is imported and the installed engine cannot run one.
    case payloadAndEngineMissing

    public init(payloadImported: Bool, engineCapable: Bool, payloadInRuntime: Bool) {
        if payloadInRuntime {
            self = .available
        } else if engineCapable {
            self = payloadImported ? .payloadNotDeployed : .payloadMissing
        } else {
            self = payloadImported ? .engineNotCapable : .payloadAndEngineMissing
        }
    }

    public static func current() -> D3DMetalReadiness {
        current(store: GPTKImporter.storeFolder, libraryFolder: WhiskyWineInstaller.libraryFolder)
    }

    static func current(store: URL, libraryFolder: URL) -> D3DMetalReadiness {
        D3DMetalReadiness(
            payloadImported: GPTKImporter.storedRecord(inStore: store) != nil,
            engineCapable: GPTKImporter.isRuntimeGPTKCapable(inLibraryFolder: libraryFolder),
            payloadInRuntime: WhiskyWineInstaller.isD3DMetalPresent(inLibraryFolder: libraryFolder)
        )
    }

    public var isAvailable: Bool {
        self == .available
    }

    public var needsCapableEngine: Bool {
        self == .engineNotCapable || self == .payloadAndEngineMissing
    }

    public var needsPayload: Bool {
        self == .payloadMissing || self == .payloadAndEngineMissing
    }
}
