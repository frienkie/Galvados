//
//  GPTKImporter+InterposerPolicy.swift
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

extension GPTKImporter {
    static let interposerPayloadVersions: Set<String> = ["4.0b2"]

    static func interposersSupport(payloadVersion version: String?) -> Bool {
        guard let version else {
            return false
        }
        return interposerPayloadVersions.contains(version)
    }

    static func deployedPayloadVersion(inLibraryFolder folder: URL) -> String? {
        frameworkVersion(
            inExternal: folder.appending(path: "Wine").appending(path: "lib").appending(path: "external")
        )
    }

    static func isStorePayloadDeployed(inLibraryFolder folder: URL, usingStore store: URL) -> Bool {
        guard storedRecord(inStore: store) != nil else {
            return false
        }
        let peDir = folder.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
            .appending(path: "x86_64-windows")
        let storeLib = store.appending(path: "lib")
        let interposed = Set(interposers.map(\.slotName))
        return forwarderDLLNames.filter { !interposed.contains($0) }.allSatisfy { name in
            isGPTKForwarder(peDir.appending(path: name), matching: storeLib)
        }
    }

    static func holdsHandPlacedPayload(inLibraryFolder folder: URL, usingStore store: URL) -> Bool {
        isDeployed(inLibraryFolder: folder) && !isStorePayloadDeployed(inLibraryFolder: folder, usingStore: store)
    }

    // MARK: - Launch

    public static func ensureVideoProcessorInstalled(bottles: [URL]) {
        ensureVideoProcessorInstalled(
            bottles: bottles, inLibraryFolder: WhiskyWineInstaller.libraryFolder, usingStore: storeFolder
        )
    }

    static func ensureVideoProcessorInstalled(bottles: [URL], inLibraryFolder folder: URL, usingStore store: URL) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard isDeployed(inLibraryFolder: folder) else {
            return
        }
        let storeDeployed = isStorePayloadDeployed(inLibraryFolder: folder, usingStore: store)
        reconcileInterposers(
            bottles: bottles,
            inLibraryFolder: folder,
            usingStore: store,
            storeDeployed: storeDeployed
        )
    }

    static func reconcileInterposers(
        bottles: [URL],
        inLibraryFolder folder: URL,
        usingStore store: URL,
        storeDeployed: Bool
    ) {
        let payloadVersion = deployedPayloadVersion(inLibraryFolder: folder)
        guard interposersSupport(payloadVersion: payloadVersion) else {
            let storeLib = storeDeployed ? store.appending(path: "lib") : nil
            for interposer in interposers {
                takeBack(interposer, fromLibraryFolder: folder, storeLib: storeLib)
            }
            return
        }
        guard storeDeployed else {
            return
        }

        var anyActive = false
        let peDir = folder.appending(path: "Wine").appending(path: "lib")
            .appending(path: "wine").appending(path: "x86_64-windows")
        let storeLib = store.appending(path: "lib")
        for interposer in interposers {
            guard has(interposer, inLibraryFolder: folder) else { continue }
            if isInstalled(interposer, inLibraryFolder: folder) {
                anyActive = true
                continue
            }
            let slot = peDir.appending(path: interposer.slotName)
            guard isGPTKForwarder(slot, matching: storeLib) else { continue }

            do {
                try install(interposer, intoLibraryFolder: folder, deployedVersion: payloadVersion)
                anyActive = true
            } catch {
                logger.error(
                    "Installing the \(interposer.label, privacy: .public) interposer failed: \(error.localizedDescription)"
                )
            }
        }
        guard anyActive else { return }
        for bottle in bottles {
            seedInterposerPlaceholders(inBottle: bottle, fromLibraryFolder: folder)
        }
    }

    // MARK: - Taking an interposer back out

    static func takeBack(_ interposer: GPTKInterposer, fromLibraryFolder folder: URL, storeLib: URL?) {
        let fileManager = FileManager.default
        let wineLib = folder.appending(path: "Wine").appending(path: "lib")
        let peDir = wineLib.appending(path: "wine").appending(path: "x86_64-windows")
        let slot = peDir.appending(path: interposer.slotName)
        let candidates = applesDLLCandidates(for: interposer, inPEDir: peDir, storeLib: storeLib)

        let shimInSlot = isInstalled(interposer, inLibraryFolder: folder)
        if shimInSlot || !fileManager.fileExists(atPath: slot.path(percentEncoded: false)) {
            let restoring = "Apple's \(interposer.slotName) for the \(interposer.label) interposer"
            guard let original = candidates.first else {
                if shimInSlot {
                    logger.error("No copy of \(restoring, privacy: .public) to put back")
                }
                return
            }
            do {
                try replaceSlot(slot, with: original)
            } catch {
                logger.error("Putting back \(restoring, privacy: .public) failed: \(error.localizedDescription)")
                return
            }
            logger.info("Put back \(restoring, privacy: .public)")
        } else {
            guard let current = try? Data(contentsOf: slot), candidates.contains(current) else {
                return
            }
        }

        try? fileManager.removeItem(at: peDir.appending(path: interposer.renamedName))
        try? fileManager.removeItem(at: wineLib.appending(path: "wine").appending(path: "x86_64-unix")
            .appending(path: interposer.renamedUnixName))
    }

    private static func applesDLLCandidates(
        for interposer: GPTKInterposer, inPEDir peDir: URL, storeLib: URL?
    ) -> [Data] {
        var candidates: [Data] = []
        if let storeLib {
            let pristine = storeLib.appending(path: "wine").appending(path: "x86_64-windows")
                .appending(path: interposer.slotName)
            if let data = try? Data(contentsOf: pristine) {
                candidates.append(data)
            }
        }
        if let renamed = try? Data(contentsOf: peDir.appending(path: interposer.renamedName)),
           let original = try? renamingExport(in: renamed, from: interposer.renamedName, to: interposer.slotName) {
            candidates.append(original)
        }
        return candidates
    }
}
