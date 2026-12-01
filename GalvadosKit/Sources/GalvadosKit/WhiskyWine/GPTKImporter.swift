//
//  GPTKImporter.swift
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
import os.log

public extension Notification.Name {
    static let gptkStateDidChange = Notification.Name("com.galvados.Galvados.gptkStateDidChange")
}

/// Errors thrown while importing or deploying a GPTK payload.
public enum GPTKImportError: LocalizedError, Equatable {
    /// No `redist/lib`-shaped payload was found under the given location.
    case payloadNotFound
    /// The payload is missing required files (names are payload-relative paths).
    case payloadIncomplete(missing: [String])
    /// A forwarder DLL is not the winebuild builtin variant Apple ships — the
    /// source is not a real GPTK payload (or is damaged).
    case forwarderNotBuiltin(String)
    /// The D3DMetal framework's version could not be read.
    case versionUnreadable
    /// An Apple binary in the payload (payload-relative path) does not carry
    /// Apple's signature for the identifier Apple gives it, on every
    /// architecture it contains, so it is not the binary Apple shipped.
    case notAppleSigned(String)
    /// The payload's `external/` folder holds an item (payload-relative path)
    /// that Apple's signatures do not cover: something added beside Apple's
    /// code or around the framework's sealed version, or a folder or link
    /// that is not what Apple ships there, such as a link out of the payload.
    case unsealedItem(String)
    /// No imported payload exists in the store to deploy or remove.
    case storeEmpty
    /// The stored payload fails the checks an import applies (the reason is
    /// the failing check's message), so it is not deployed.
    case storeNotVerified(String)

    public var errorDescription: String? {
        switch self {
        case .payloadNotFound:
            String(localized: "gptk.error.payloadNotFound")
        case let .payloadIncomplete(missing):
            String(localized: "gptk.error.payloadIncomplete") + " " + missing.joined(separator: ", ")
        case let .forwarderNotBuiltin(name):
            String(localized: "gptk.error.forwarderNotBuiltin") + " " + name
        case .versionUnreadable:
            String(localized: "gptk.error.versionUnreadable")
        case let .notAppleSigned(name):
            String(localized: "gptk.error.notAppleSigned") + " " + name
        case let .unsealedItem(path):
            String(localized: "gptk.error.unsealedItem") + " " + path
        case .storeEmpty:
            String(localized: "gptk.error.storeEmpty")
        case let .storeNotVerified(reason):
            String(localized: "gptk.error.storeNotVerified") + " " + reason
        }
    }
}

/// A located and validated GPTK payload (Apple's `redist/lib` layout).
public struct GPTKPayload: Equatable, Sendable {
    /// The folder containing `external/` and `wine/`.
    public let libRoot: URL
    /// The D3DMetal framework version, e.g. `"4.0b2"`.
    public let version: String
}

/// What the store holds after a successful import.
public struct GPTKStoreRecord: Codable, Equatable, Sendable {
    /// The imported D3DMetal framework version, e.g. `"4.0b2"`.
    public let gptkVersion: String
    /// When the payload was imported.
    public let importedAt: Date
}

/// Imports Apple's Game Porting Toolkit evaluation environment so the
/// D3DMetal backend can become real.
public enum GPTKImporter {
    static let logger = Logger(subsystem: Bundle.galvadosBundleIdentifier, category: "GPTKImporter")

    /// The D3D forwarders Apple ships, and the only ones deployed. GPTK 4 has
    /// no d3d9 forwarder.
    static let forwarderDLLNames = ["d3d10.dll", "d3d11.dll", "d3d12.dll", "dxgi.dll"]

    /// Apple's NVIDIA bridges.
    static let nvidiaBridgeDLLNames = ["nvapi64.dll", "nvngx-on-metalfx.dll"]

    /// Apple's NVAPI, deployed under the name it ships as.
    static let nvapiBridgeName = "nvapi64.dll"
    /// Its unix half, sharing the payload's dylib like every other bridge.
    static let nvapiBridgeUnixName = "nvapi64.so"

    /// Enough bytes to hold the winebuild marker at offset 0x40.
    static let builtinMarkerMinimumLength = 0x50

    /// The unix-side bridge names; each is a symlink to
    /// `../../external/libd3dshared.dylib`, whose `@loader_path` rpath then
    /// finds the framework beside it.
    static let unixLibraryNames = ["d3d10.so", "d3d11.so", "d3d12.so", "dxgi.so"]

    /// The symlink target for every unix bridge name, relative to
    /// `wine/x86_64-unix/`.
    static let unixLinkDestination = "../../external/libd3dshared.dylib"

    /// The pristine payload store: `D3DMetal/`, a sibling of `Libraries/`.
    public static var storeFolder: URL {
        storeFolder(inApplicationFolder: WhiskyWineInstaller.applicationFolder)
    }

    /// Testable seam for ``storeFolder``.
    static func storeFolder(inApplicationFolder folder: URL) -> URL {
        folder.appending(path: "D3DMetal")
    }

    // MARK: - Locating

    /// Finds Apple's `lib` payload root at or under `url`.
    public static func locatePayload(under url: URL) -> URL? {
        let resources = url.appending(path: "Contents").appending(path: "Resources")
        let candidates = [
            url,
            url.appending(path: "lib"),
            url.appending(path: "redist").appending(path: "lib"),
            resources.appending(path: "wine").appending(path: "lib"),
            resources.appending(path: "redist").appending(path: "lib"),
            resources.appending(path: "lib")
        ]
        return candidates.first(where: isPayloadRoot)
    }

    /// A payload root has the shared dylib and at least one forwarder in
    /// Apple's layout. Full completeness is ``validatePayload(at:)``'s job.
    static func isPayloadRoot(_ url: URL) -> Bool {
        let fileManager = FileManager.default
        let dylib = url.appending(path: "external").appending(path: "libd3dshared.dylib")
        let dxgi = url.appending(path: "wine").appending(path: "x86_64-windows").appending(path: "dxgi.dll")
        return fileManager.fileExists(atPath: dylib.path(percentEncoded: false)) &&
            fileManager.fileExists(atPath: dxgi.path(percentEncoded: false))
    }

    /// Whether `url` is readable and long enough for the marker check.
    static func canHoldBuiltinMarker(_ url: URL) -> Bool {
        let path = url.path(percentEncoded: false)
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attributes[.size] as? Int
        else { return false }
        return size >= builtinMarkerMinimumLength
    }

    // MARK: - Validation

    /// Validates completeness and authenticity of the payload at `libRoot` and
    /// reads its version.
    public static func validatePayload(
        at libRoot: URL,
        isAppleSigned: (_ code: URL, _ identifier: String) -> Bool = GPTKImporter.isAppleSigned(_:identifier:)
    ) throws -> GPTKPayload {
        let fileManager = FileManager.default
        let peDir = libRoot.appending(path: "wine").appending(path: "x86_64-windows")
        let external = libRoot.appending(path: "external")

        var missing: [String] = []
        for name in forwarderDLLNames
            where !fileManager.fileExists(atPath: peDir.appending(path: name).path(percentEncoded: false)) {
            missing.append("wine/x86_64-windows/\(name)")
        }
        for path in ["libd3dshared.dylib", "D3DMetal.framework"]
            where !fileManager.fileExists(atPath: external.appending(path: path).path(percentEncoded: false)) {
            missing.append("external/\(path)")
        }
        guard missing.isEmpty else {
            throw GPTKImportError.payloadIncomplete(missing: missing)
        }

        for name in forwarderDLLNames {
            let dll = peDir.appending(path: name)
            guard canHoldBuiltinMarker(dll), (try? Wine.isNativePE(dll)) == false else {
                throw GPTKImportError.forwarderNotBuiltin(name)
            }
        }

        guard let version = frameworkVersion(inExternal: external) else {
            throw GPTKImportError.versionUnreadable
        }

        for code in appleSignedCode where !isAppleSigned(external.appending(path: code.name), code.identifier) {
            throw GPTKImportError.notAppleSigned("external/\(code.name)")
        }
        if let item = unsealedItem(inExternal: external) {
            throw GPTKImportError.unsealedItem(item)
        }
        return GPTKPayload(libRoot: libRoot, version: version)
    }

    /// Reads `CFBundleShortVersionString` from the framework's Info.plist.
    static func frameworkVersion(inExternal external: URL) -> String? {
        let framework = external.appending(path: "D3DMetal.framework")
        let candidates = [
            framework.appending(path: "Versions").appending(path: "A")
                .appending(path: "Resources").appending(path: "Info.plist"),
            framework.appending(path: "Resources").appending(path: "Info.plist")
        ]
        for plist in candidates {
            guard let data = try? Data(contentsOf: plist),
                  let dict = try? PropertyListSerialization.propertyList(
                      from: data, format: nil
                  ) as? [String: Any],
                  let version = dict["CFBundleShortVersionString"] as? String,
                  !version.isEmpty
            else { continue }
            return version
        }
        return nil
    }

    // MARK: - Import

    /// Copies a validated payload into the store and records its version.
    @discardableResult
    public static func importPayload(_ payload: GPTKPayload) throws -> GPTKStoreRecord {
        try importPayload(payload, intoStore: storeFolder, revalidatingWith: isAppleSigned(_:identifier:))
    }

    /// Testable seam for ``importPayload(_:)``.
    @discardableResult
    static func importPayload(
        _ payload: GPTKPayload,
        intoStore store: URL,
        revalidatingWith isAppleSigned: ((_ code: URL, _ identifier: String) -> Bool)? = nil
    ) throws -> GPTKStoreRecord {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let fileManager = FileManager.default
        let libDest = store.appending(path: "lib")
        let staging = store.appending(path: "lib.staging")
        let backup = store.appending(path: "lib.backup")

        try fileManager.createDirectory(at: store, withIntermediateDirectories: true)
        try? fileManager.removeItem(at: staging)
        try? fileManager.removeItem(at: backup)
        var version = payload.version
        var movedOldToBackup = false
        do {
            try fileManager.copyItem(at: payload.libRoot.resolvingSymlinksInPath(), to: staging)
            try linkUnixBridges(inPayload: staging)
            if let isAppleSigned {
                version = try validatePayload(at: staging, isAppleSigned: isAppleSigned).version
            }
            if (try? fileManager.attributesOfItem(atPath: libDest.path(percentEncoded: false))) != nil {
                try fileManager.moveItem(at: libDest, to: backup)
                movedOldToBackup = true
            }
            try fileManager.moveItem(at: staging, to: libDest)
            if movedOldToBackup {
                try? fileManager.removeItem(at: backup)
            }
        } catch {
            if movedOldToBackup,
               !fileManager.fileExists(atPath: libDest.path(percentEncoded: false)) {
                try? fileManager.moveItem(at: backup, to: libDest)
            }
            try? fileManager.removeItem(at: staging)
            throw error
        }

        let record = GPTKStoreRecord(gptkVersion: version, importedAt: Date())
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try encoder.encode(record).write(to: recordURL(inStore: store), options: .atomic)
        if isAppleSigned != nil {
            stampStoreVerified(inStore: store)
        }
        logger.info("Imported GPTK payload \(record.gptkVersion, privacy: .public) into store")
        return record
    }

    /// Recreates the unix bridge names in the payload at `libRoot` as symlinks
    /// to its shared library.
    private static func linkUnixBridges(inPayload libRoot: URL) throws {
        let fileManager = FileManager.default
        let unixDir = libRoot.appending(path: "wine").appending(path: "x86_64-unix")
        try fileManager.createDirectory(at: unixDir, withIntermediateDirectories: true)
        for name in unixLibraryNames {
            let link = unixDir.appending(path: name)
            try? fileManager.removeItem(at: link)
            try fileManager.createSymbolicLink(
                atPath: link.path(percentEncoded: false),
                withDestinationPath: unixLinkDestination
            )
        }
    }

    /// The stored payload's record, or `nil` when the store is absent or its
    /// payload is incomplete.
    public static func storedRecord() -> GPTKStoreRecord? {
        storedRecord(inStore: storeFolder)
    }

    /// Testable seam for ``storedRecord()``.
    static func storedRecord(inStore store: URL) -> GPTKStoreRecord? {
        guard let data = try? Data(contentsOf: recordURL(inStore: store)),
              let record = try? PropertyListDecoder().decode(GPTKStoreRecord.self, from: data),
              isPayloadRoot(store.appending(path: "lib"))
        else { return nil }
        return record
    }

    /// Deletes the store, payload and record together.
    public static func removeStore() throws {
        try removeStore(at: storeFolder)
    }

    static func recordURL(inStore store: URL) -> URL {
        store.appending(path: "D3DMetalVersion.plist")
    }
}
