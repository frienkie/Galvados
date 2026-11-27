//
//  GPTKImporter+StoreVerification.swift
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

import CryptoKit
import Foundation

/// The outcome of checking the stored payload, kept in the store beside it
/// with a fingerprint of the store contents that were checked.
struct GPTKStoreStamp: Codable, Equatable, Sendable {
    /// ``GPTKImporter/storeFingerprint(inStore:)`` when the check ran.
    let fingerprint: String
    /// Why the check failed, or `nil` when it passed.
    let failure: String?
}

/// Whether the stored payload passes the checks an import applies.
public enum GPTKStoreVerdict: Equatable, Sendable {
    case verified
    case failed(reason: String)
}

/// Checks a stored payload that no import has vouched for.
extension GPTKImporter {
    @discardableResult
    public static func verifyStoredPayload() -> GPTKStoreVerdict? {
        verifyStoredPayload(
            inStore: storeFolder,
            libraryFolder: WhiskyWineInstaller.libraryFolder,
            isAppleSigned: isAppleSigned(_:identifier:)
        )
    }

    @discardableResult
    static func verifyStoredPayload(
        inStore store: URL,
        libraryFolder folder: URL,
        isAppleSigned: (_ code: URL, _ identifier: String) -> Bool
    ) -> GPTKStoreVerdict? {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let verdict = storeVerdict(inStore: store, isAppleSigned: isAppleSigned)
        if case .failed = verdict, isStorePayloadDeployed(inLibraryFolder: folder, usingStore: store) {
            logger.warning("The stored GPTK payload failed its checks; it stays deployed until it is re-imported")
        }
        return verdict
    }

    static func storeVerdict(
        inStore store: URL,
        isAppleSigned: (_ code: URL, _ identifier: String) -> Bool
    ) -> GPTKStoreVerdict? {
        guard storedRecord(inStore: store) != nil, let fingerprint = storeFingerprint(inStore: store) else {
            return nil
        }
        if let stamp = storeStamp(inStore: store), stamp.fingerprint == fingerprint {
            return verdict(of: stamp)
        }

        let stamp: GPTKStoreStamp
        do {
            _ = try validatePayload(at: store.appending(path: "lib"), isAppleSigned: isAppleSigned)
            stamp = GPTKStoreStamp(fingerprint: fingerprint, failure: nil)
            logger.info("The stored GPTK payload passed its checks")
        } catch {
            stamp = GPTKStoreStamp(fingerprint: fingerprint, failure: error.localizedDescription)
            logger.error("The stored GPTK payload failed its checks: \(error.localizedDescription, privacy: .public)")
        }
        writeStoreStamp(stamp, inStore: store)
        return verdict(of: stamp)
    }

    static func storeVerificationFailure(inStore store: URL) -> String? {
        guard storedRecord(inStore: store) != nil,
              let stamp = storeStamp(inStore: store),
              stamp.fingerprint == storeFingerprint(inStore: store)
        else { return nil }
        return stamp.failure
    }

    static func stampStoreVerified(inStore store: URL) {
        guard let fingerprint = storeFingerprint(inStore: store) else { return }
        writeStoreStamp(GPTKStoreStamp(fingerprint: fingerprint, failure: nil), inStore: store)
    }

    // MARK: - Fingerprint

    static func storeFingerprint(inStore store: URL) -> String? {
        let fileManager = FileManager.default
        let lib = store.appending(path: "lib")
        let libPath = lib.path(percentEncoded: false)
        guard let record = try? Data(contentsOf: recordURL(inStore: store)),
              let entries = try? fileManager.subpathsOfDirectory(atPath: libPath)
        else { return nil }

        var hasher = SHA256()
        hasher.update(data: record)
        for entry in entries.sorted() {
            let path = lib.appending(path: entry).path(percentEncoded: false)
            let attributes = (try? fileManager.attributesOfItem(atPath: path)) ?? [:]
            let type = (attributes[.type] as? FileAttributeType)?.rawValue ?? "?"
            let size = (attributes[.size] as? NSNumber)?.int64Value ?? -1
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSinceReferenceDate ?? 0
            let link = type == FileAttributeType.typeSymbolicLink.rawValue
                ? (try? fileManager.destinationOfSymbolicLink(atPath: path)) ?? "" : ""
            hasher.update(data: Data("\(entry)\u{0}\(type)\u{0}\(size)\u{0}\(modified)\u{0}\(link)\n".utf8))
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Stamp

    static func storeStampURL(inStore store: URL) -> URL {
        store.appending(path: "D3DMetalVerification.plist")
    }

    static func storeStamp(inStore store: URL) -> GPTKStoreStamp? {
        guard let data = try? Data(contentsOf: storeStampURL(inStore: store)) else { return nil }
        return try? PropertyListDecoder().decode(GPTKStoreStamp.self, from: data)
    }

    private static func writeStoreStamp(_ stamp: GPTKStoreStamp, inStore store: URL) {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        do {
            try encoder.encode(stamp).write(to: storeStampURL(inStore: store), options: .atomic)
        } catch {
            logger.error("Recording the GPTK store check failed: \(error.localizedDescription)")
        }
    }

    private static func verdict(of stamp: GPTKStoreStamp) -> GPTKStoreVerdict {
        stamp.failure.map { .failed(reason: $0) } ?? .verified
    }
}
