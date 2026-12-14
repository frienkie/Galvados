//
//  GPTKImporter+Deployment.swift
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

struct GPTKOriginalsRecord: Codable, Equatable, Sendable {
    let runtimeVersion: String
}

/// Runtime capability gating and deployment of the stored payload into the
/// Wine tree (Apple's documented layout).
extension GPTKImporter {
    // MARK: - Runtime capability

    /// Whether the installed runtime's Wine build can execute GPTK payloads.
    public static func isRuntimeGPTKCapable() -> Bool {
        isRuntimeGPTKCapable(inLibraryFolder: WhiskyWineInstaller.libraryFolder)
    }

    static func isRuntimeGPTKCapable(inLibraryFolder folder: URL) -> Bool {
        let plist = folder.appending(path: "WhiskyWineVersion").appendingPathExtension("plist")
        return WhiskyWineInstaller.whiskyWineInfo(at: plist)?.gptkCapable == true
    }

    // MARK: - Deployment

    /// Whether the payload is deployed into the runtime tree.
    public static func isDeployed() -> Bool {
        isDeployed(inLibraryFolder: WhiskyWineInstaller.libraryFolder)
    }

    /// Testable seam for ``isDeployed()``: the unix bridge for dxgi and the
    /// shared dylib both present in the Wine tree.
    static func isDeployed(inLibraryFolder folder: URL) -> Bool {
        let lib = folder.appending(path: "Wine").appending(path: "lib")
        let bridge = lib.appending(path: "wine").appending(path: "x86_64-unix").appending(path: "dxgi.so")
        let dylib = sharedLibrary(inLibraryFolder: folder)
        let fileManager = FileManager.default
        return fileManager.fileExists(atPath: bridge.path(percentEncoded: false)) &&
            fileManager.fileExists(atPath: dylib.path(percentEncoded: false))
    }

    /// Apple's `libd3dshared.dylib` in the runtime tree under `folder`.
    public static func sharedLibrary(inLibraryFolder folder: URL) -> URL {
        folder.appending(path: "Wine").appending(path: "lib")
            .appending(path: "external").appending(path: "libd3dshared.dylib")
    }

    /// Deploys the stored payload into the runtime tree per Apple's documented layout.
    public static func deployStoredPayload() throws {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let store = storeFolder
        if case let .failed(reason) = storeVerdict(inStore: store, isAppleSigned: isAppleSigned(_:identifier:)) {
            throw GPTKImportError.storeNotVerified(reason)
        }
        try deploy(fromStore: store, intoLibraryFolder: WhiskyWineInstaller.libraryFolder)
    }

    /// 校验存储库并在运行时支持且未部署时完成部署（不覆盖手放负载），返回最终校验结论
    public static func verifyAndDeployStoredPayloadIfMissing() -> GPTKStoreVerdict? {
        verifyAndDeployStoredPayloadIfMissing(
            fromStore: storeFolder,
            intoLibraryFolder: WhiskyWineInstaller.libraryFolder,
            isAppleSigned: isAppleSigned(_:identifier:)
        ).verdict
    }

    static func verifyAndDeployStoredPayloadIfMissing(
        fromStore store: URL,
        intoLibraryFolder folder: URL,
        isAppleSigned: (_ code: URL, _ identifier: String) -> Bool
    ) -> (verdict: GPTKStoreVerdict?, didDeploy: Bool) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let verdict = verifyStoredPayload(inStore: store, libraryFolder: folder, isAppleSigned: isAppleSigned)
        guard verdict == .verified,
              storedRecord(inStore: store) != nil,
              isRuntimeGPTKCapable(inLibraryFolder: folder),
              !WhiskyWineInstaller.isD3DMetalPresent(inLibraryFolder: folder),
              !holdsHandPlacedPayload(inLibraryFolder: folder, usingStore: store) else {
            return (verdict, false)
        }
        do {
            try deploy(fromStore: store, intoLibraryFolder: folder)
            return (verdict, true)
        } catch {
            logger.error("Deploying the stored GPTK payload failed: \(error.localizedDescription)")
            return (verdict, false)
        }
    }

    /// 启动时单次持锁维护已存储与已部署的 GPTK 负载（部署缺失负载、补齐桥接与占位符）
    public static func maintainDeploymentOnLaunch(bottles: [URL]) {
        maintainDeploymentOnLaunch(
            bottles: bottles,
            inLibraryFolder: WhiskyWineInstaller.libraryFolder,
            usingStore: storeFolder,
            isAppleSigned: isAppleSigned(_:identifier:)
        )
    }

    static func maintainDeploymentOnLaunch(
        bottles: [URL],
        inLibraryFolder folder: URL,
        usingStore store: URL,
        isAppleSigned: (_ code: URL, _ identifier: String) -> Bool
    ) {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let (_, didDeploy) = verifyAndDeployStoredPayloadIfMissing(
            fromStore: store,
            intoLibraryFolder: folder,
            isAppleSigned: isAppleSigned
        )
        if didDeploy {
            // deploy() 已完成 MetalFX / NVAPI / Interposer 部署，此处仅补全各容器占位文件
            if interposersSupport(payloadVersion: deployedPayloadVersion(inLibraryFolder: folder)) {
                for bottle in bottles {
                    seedInterposerPlaceholders(inBottle: bottle, fromLibraryFolder: folder)
                }
            }
            return
        }
        guard isDeployed(inLibraryFolder: folder) else { return }
        let storeDeployed = isStorePayloadDeployed(inLibraryFolder: folder, usingStore: store)
        if storeDeployed {
            do {
                try installMetalFXBridge(intoLibraryFolder: folder, usingStore: store)
            } catch {
                logger.error("Installing the MetalFX bridge failed: \(error.localizedDescription)")
            }
            do {
                try installNVAPIBridge(intoLibraryFolder: folder, usingStore: store)
            } catch {
                logger.error("Installing Apple's NVAPI failed: \(error.localizedDescription)")
            }
        }
        reconcileInterposers(
            bottles: bottles,
            inLibraryFolder: folder,
            usingStore: store,
            storeDeployed: storeDeployed
        )
    }

    /// Re-deploys any stored GPTK payload immediately after a runtime install/upgrade.
    static func redeployAfterRuntimeInstall(intoLibraryFolder library: URL, inApplicationFolder destination: URL) {
        guard isRuntimeGPTKCapable(inLibraryFolder: library) else { return }
        deployStoredPayloadIfPresent(
            fromStore: storeFolder(inApplicationFolder: destination),
            intoLibraryFolder: library,
            isAppleSigned: isAppleSigned(_:identifier:)
        )
    }

    /// Deploys the stored payload into a GPTK-capable runtime that has no
    /// D3DMetal yet, reporting whether it deployed.
    @discardableResult
    public static func deployStoredPayloadIfMissing() -> Bool {
        deployStoredPayloadIfMissing(
            fromStore: storeFolder,
            intoLibraryFolder: WhiskyWineInstaller.libraryFolder,
            isAppleSigned: isAppleSigned(_:identifier:)
        )
    }

    @discardableResult
    static func deployStoredPayloadIfMissing(
        fromStore store: URL,
        intoLibraryFolder folder: URL,
        isAppleSigned: (_ code: URL, _ identifier: String) -> Bool
    ) -> Bool {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard isRuntimeGPTKCapable(inLibraryFolder: folder),
              !WhiskyWineInstaller.isD3DMetalPresent(inLibraryFolder: folder)
        else { return false }
        return deployStoredPayloadIfPresent(fromStore: store, intoLibraryFolder: folder, isAppleSigned: isAppleSigned)
    }

    @discardableResult
    static func deployStoredPayloadIfPresent(
        fromStore store: URL,
        intoLibraryFolder folder: URL,
        isAppleSigned: (_ code: URL, _ identifier: String) -> Bool
    ) -> Bool {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard storedRecord(inStore: store) != nil else { return false }
        let verdict = verifyStoredPayload(inStore: store, libraryFolder: folder, isAppleSigned: isAppleSigned)
        guard verdict == .verified else {
            logger.info("Left the stored GPTK payload undeployed: it fails the checks an import applies")
            return false
        }
        guard !holdsHandPlacedPayload(inLibraryFolder: folder, usingStore: store) else {
            logger.info("Left the GPTK payload copied into the runtime by hand in place of the stored one")
            return false
        }
        do {
            try deploy(fromStore: store, intoLibraryFolder: folder)
            return true
        } catch {
            logger.error("Deploying the stored GPTK payload failed: \(error.localizedDescription)")
            return false
        }
    }

    static func runtimeVersionStamp(inLibraryFolder folder: URL) -> String? {
        let plist = folder.appending(path: "WhiskyWineVersion").appendingPathExtension("plist")
        guard let info = WhiskyWineInstaller.whiskyWineInfo(at: plist) else { return nil }
        return "\(info.version.major).\(info.version.minor).\(info.version.patch)"
    }

    static func originalsRecordURL(inStore store: URL) -> URL {
        store.appending(path: "originals").appending(path: "OriginalsVersion.plist")
    }

    static func originalsRecord(inStore store: URL) -> GPTKOriginalsRecord? {
        guard let data = try? Data(contentsOf: originalsRecordURL(inStore: store)) else { return nil }
        return try? PropertyListDecoder().decode(GPTKOriginalsRecord.self, from: data)
    }

    private static func prepareOriginals(inStore store: URL, forLibraryFolder folder: URL) throws {
        let fileManager = FileManager.default
        let originals = store.appending(path: "originals")
        let runtimeStamp = runtimeVersionStamp(inLibraryFolder: folder)

        if originalsRecord(inStore: store)?.runtimeVersion != runtimeStamp {
            try? fileManager.removeItem(at: originals)
        }
        try fileManager.createDirectory(at: originals, withIntermediateDirectories: true)

        guard let runtimeStamp else { return }
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .xml
        try encoder.encode(GPTKOriginalsRecord(runtimeVersion: runtimeStamp))
            .write(to: originalsRecordURL(inStore: store))
    }

    static func deploy(fromStore store: URL, intoLibraryFolder folder: URL) throws {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        guard storedRecord(inStore: store) != nil else {
            throw GPTKImportError.storeEmpty
        }
        let fileManager = FileManager.default
        let storeLib = store.appending(path: "lib")
        let wineLib = folder.appending(path: "Wine").appending(path: "lib")
        let peDir = wineLib.appending(path: "wine").appending(path: "x86_64-windows")
        let unixDir = wineLib.appending(path: "wine").appending(path: "x86_64-unix")
        let originals = store.appending(path: "originals")
        try prepareOriginals(inStore: store, forLibraryFolder: folder)

        removeVideoProcessor(fromLibraryFolder: folder, usingStore: store)

        for name in forwarderDLLNames {
            let target = peDir.appending(path: name)
            let backup = originals.appending(path: name)
            if fileManager.fileExists(atPath: target.path(percentEncoded: false)) {
                if !fileManager.fileExists(atPath: backup.path(percentEncoded: false)),
                   !isGPTKForwarder(target, matching: storeLib) {
                    try fileManager.moveItem(at: target, to: backup)
                } else {
                    try fileManager.removeItem(at: target)
                }
            }
            try fileManager.copyItem(
                at: storeLib.appending(path: "wine").appending(path: "x86_64-windows").appending(path: name),
                to: target
            )
        }

        try fileManager.createDirectory(at: unixDir, withIntermediateDirectories: true)
        for name in unixLibraryNames {
            let link = unixDir.appending(path: name)
            try? fileManager.removeItem(at: link)
            try fileManager.createSymbolicLink(
                atPath: link.path(percentEncoded: false),
                withDestinationPath: unixLinkDestination
            )
        }

        let externalDest = wineLib.appending(path: "external")
        if fileManager.fileExists(atPath: externalDest.path(percentEncoded: false)) {
            try fileManager.removeItem(at: externalDest)
        }
        try fileManager.copyItem(at: storeLib.appending(path: "external"), to: externalDest)
        try installMetalFXBridge(intoLibraryFolder: folder, usingStore: store)
        let payloadVersion = deployedPayloadVersion(inLibraryFolder: folder)
        for interposer in interposers {
            try install(interposer, intoLibraryFolder: folder, deployedVersion: payloadVersion)
        }
        try installNVAPIBridge(intoLibraryFolder: folder, usingStore: store)
        logger.info("Deployed GPTK payload into the runtime tree")
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .gptkStateDidChange, object: nil)
        }
    }

    static func isGPTKForwarder(_ dll: URL, matching storeLib: URL) -> Bool {
        let storeDLL = storeLib.appending(path: "wine").appending(path: "x86_64-windows")
            .appending(path: dll.lastPathComponent)
        return FileManager.default.contentsEqual(
            atPath: dll.path(percentEncoded: false),
            andPath: storeDLL.path(percentEncoded: false)
        )
    }

    /// Removes the payload from the runtime tree and restores the backed-up
    /// Wine originals.
    public static func removeDeployedPayload() throws {
        try remove(fromLibraryFolder: WhiskyWineInstaller.libraryFolder, usingStore: storeFolder)
    }

    static func remove(fromLibraryFolder folder: URL, usingStore store: URL) throws {
        mutationLock.lock()
        defer { mutationLock.unlock() }
        let fileManager = FileManager.default
        let wineLib = folder.appending(path: "Wine").appending(path: "lib")
        let peDir = wineLib.appending(path: "wine").appending(path: "x86_64-windows")
        let unixDir = wineLib.appending(path: "wine").appending(path: "x86_64-unix")
        let originals = store.appending(path: "originals")
        let storeLib = store.appending(path: "lib")

        let storedRuntime = originalsRecord(inStore: store)?.runtimeVersion
        let currentRuntime = runtimeVersionStamp(inLibraryFolder: folder)
        // 两端版本号均非 nil 且相等时才说明 originals 备份对应当前运行时，防止 nil == nil 误判
        let originalsAreCurrent = storedRuntime != nil && storedRuntime == currentRuntime

        removeMetalFXBridge(fromLibraryFolder: folder, usingStore: store)
        removeVideoProcessor(fromLibraryFolder: folder, usingStore: store)
        removeNVAPIBridge(fromLibraryFolder: folder, usingStore: store)

        for name in forwarderDLLNames {
            let backup = originals.appending(path: name)
            let hasBackup = fileManager.fileExists(atPath: backup.path(percentEncoded: false))

            guard originalsAreCurrent else {
                if hasBackup {
                    try fileManager.removeItem(at: backup)
                }
                continue
            }

            let deployed = peDir.appending(path: name)
            if fileManager.fileExists(atPath: deployed.path(percentEncoded: false)) {
                guard isGPTKForwarder(deployed, matching: storeLib) else { continue }
                try fileManager.removeItem(at: deployed)
            }
            if hasBackup {
                try fileManager.moveItem(at: backup, to: deployed)
            }
        }

        for name in unixLibraryNames {
            try? fileManager.removeItem(at: unixDir.appending(path: name))
        }

        let external = wineLib.appending(path: "external")
        if fileManager.fileExists(atPath: external.path(percentEncoded: false)) {
            try fileManager.removeItem(at: external)
        }
        logger.info("Removed GPTK payload from the runtime tree")
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .gptkStateDidChange, object: nil)
        }
    }
}
