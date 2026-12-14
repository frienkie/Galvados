//
//  WineWinMMBridge.swift
//  GalvadosKit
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

import Darwin
import Foundation
import os

/// Gives game-local WinMM proxies (such as AheadLib patches) a system DLL with the legacy exports
/// they check during initialization. Standard exports forward to the renamed Wine implementation;
/// legacy stubs satisfy symbol lookup but do not implement the underlying Windows operations.
enum WineWinMMBridge {
    enum BridgeArchitecture: CaseIterable, Hashable, Sendable {
        case x86
        case x64

        var machine: UInt16 { self == .x86 ? 0x014C : 0x8664 }
        var optionalHeaderMagic: UInt16 { self == .x86 ? 0x010B : 0x020B }

        var runtimeArchFolder: String {
            switch self {
            case .x86:
                return "i386-windows"
            case .x64:
                return "x86_64-windows"
            }
        }

        var containerWindowsSubdir: String {
            switch self {
            case .x86:
                return "syswow64"
            case .x64:
                return "system32"
            }
        }
    }

    struct StubExport: Equatable, Sendable {
        let name: String
        /// 32 位 x86 stdcall 返回前需要弹出的参数栈字节数；64 位与 cdecl 忽略该值。
        let x86StackBytes: UInt16
    }

    struct NamedExport: Equatable, Sendable {
        let name: String
        let ordinalIndex: UInt16
    }

    struct SourceExports: Equatable, Sendable {
        let ordinalBase: UInt32
        let functionCount: UInt32
        let namedExports: [NamedExport]
        let nonameOrdinalIndices: [UInt16]
    }

    enum BridgeError: LocalizedError, Equatable {
        case malformedPE(String)
        case missingSourceDLL(String)
        case sourceNotBuiltin(String)
        case unexpectedExportModuleName(String)
        case exportCountOverflow
        case missingSystemDirectory
        case unsafePath(String)

        var errorDescription: String? {
            switch self {
            case let .malformedPE(detail):
                return "Malformed winmm.dll PE image: \(detail)"
            case let .missingSourceDLL(path):
                return "Missing Wine builtin winmm.dll at \(path)"
            case let .sourceNotBuiltin(path):
                return "Source winmm.dll is not a Wine builtin DLL: \(path)"
            case let .unexpectedExportModuleName(found):
                return "Unexpected export module name '\(found)' in winmm.dll"
            case .exportCountOverflow:
                return "Too many winmm exports for 16-bit ordinal table"
            case .missingSystemDirectory:
                return "The Wine bottle does not have an initialized Windows system directory"
            case let .unsafePath(name):
                return "Refusing to replace an unmanaged WinMM file or follow a bottle link: \(name)"
            }
        }
    }

    private struct CacheKey: Hashable, Sendable {
        let sourcePath: String
        let fileSize: Int64
        let modificationTime: Date?
    }

    private struct CachedArtifacts: Sendable {
        let winmbData: Data
        let bridgeData: Data
    }

    /// 写入桥接 PE 文件偏移 `0x50..<0x60` 的自有签名，用于区分“Galvados 桥接 DLL”与“用户手动放入的原生 DLL”。
    private static let bridgeMarker = Data("GalvadosWinMMv1\0".utf8)
    private static let backedMarker = Data("GalvadosWinMBv1\0".utf8)
    private static let bridgeMarkerOffset = 0x50
    static let targetModuleName = "winmm.dll"
    static let backedModuleName = "winmb.dll"
    static let backedModuleStem = "winmb"

    private static let cacheLock = OSAllocatedUnfairLock(initialState: [CacheKey: CachedArtifacts]())
    private static let deployLock = NSLock()

    /// Legacy/internal names checked by generated proxies during DllMain. These are lookup
    /// compatibility stubs, not implementations of the legacy APIs.
    static let legacyStubExports: [StubExport] = [
        StubExport(name: "NotifyCallbackData", x86StackBytes: 20),
        StubExport(name: "WOW32DriverCallback", x86StackBytes: 28),
        StubExport(name: "WOW32ResolveMultiMediaHandle", x86StackBytes: 24),
        StubExport(name: "WOWAppExit", x86StackBytes: 4),
        StubExport(name: "aux32Message", x86StackBytes: 20),
        StubExport(name: "joy32Message", x86StackBytes: 20),
        StubExport(name: "mci32Message", x86StackBytes: 20),
        StubExport(name: "mid32Message", x86StackBytes: 20),
        StubExport(name: "mod32Message", x86StackBytes: 20),
        StubExport(name: "mxd32Message", x86StackBytes: 20),
        StubExport(name: "tid32Message", x86StackBytes: 20),
        StubExport(name: "wid32Message", x86StackBytes: 20),
        StubExport(name: "wod32Message", x86StackBytes: 20),
        StubExport(name: "MigrateAllDrivers", x86StackBytes: 0),
        StubExport(name: "MigrateSoundEvents", x86StackBytes: 0),
        StubExport(name: "WinmmLogon", x86StackBytes: 4),
        StubExport(name: "WinmmLogoff", x86StackBytes: 0),
        StubExport(name: "winmmDbgOut", x86StackBytes: 0),
        StubExport(name: "winmmSetDebugLevel", x86StackBytes: 4),
        StubExport(name: "mmDrvInstall", x86StackBytes: 16),
        StubExport(name: "gfxAddGfx", x86StackBytes: 20),
        StubExport(name: "gfxBatchChange", x86StackBytes: 24),
        StubExport(name: "gfxCreateGfxFactoriesList", x86StackBytes: 8),
        StubExport(name: "gfxCreateZoneFactoriesList", x86StackBytes: 4),
        StubExport(name: "gfxDestroyDeviceInterfaceList", x86StackBytes: 4),
        StubExport(name: "gfxEnumerateGfxs", x86StackBytes: 12),
        StubExport(name: "gfxLogoff", x86StackBytes: 0),
        StubExport(name: "gfxLogon", x86StackBytes: 4),
        StubExport(name: "gfxModifyGfx", x86StackBytes: 8),
        StubExport(name: "gfxOpenGfx", x86StackBytes: 8),
        StubExport(name: "gfxRemoveGfx", x86StackBytes: 4)
    ]

    static func resetCache() {
        cacheLock.withLock { $0.removeAll() }
    }

    // MARK: - 检测与 WINEDLLOVERRIDES 合并

    /// 判断目标程序同级目录是否存在第三方 Native `winmm.dll`（大小写不敏感）。
    static func hasLocalWinMMProxy(for executableURL: URL?) -> Bool {
        guard let executableURL else { return false }
        let folderURL = executableURL.deletingLastPathComponent()
        let fileManager = FileManager.default
        guard let entries = try? fileManager.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: []
        ) else {
            return false
        }

        for entry in entries where entry.lastPathComponent.lowercased() == targetModuleName {
            let values = try? entry.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey])
            guard values?.isRegularFile == true else { continue }
            guard isNativeWinMMDLL(entry, excludingMarker: bridgeMarker) else { continue }
            return true
        }
        return false
    }

    /// 检查用户自定义环境变量是否已显式声明 `winmm`（含任意模式，如禁用 `winmm=b`）。
    static func overridesExplicitlyConfigureWinMM(_ overrides: String?) -> Bool {
        guard let overrides, !overrides.isEmpty else { return false }
        return parseOverrideEntries(overrides).contains { isWinMMEntryName($0.name) }
    }

    /// 检查 `WINEDLLOVERRIDES` 中是否显式要求加载 Native `winmm`（例如 `winmm=n` 或 `winmm=n,b`）。
    static func overridesRequestNativeWinMM(_ overrides: String?) -> Bool {
        guard let overrides, !overrides.isEmpty else { return false }
        return parseOverrideEntries(overrides).contains { entry in
            guard isWinMMEntryName(entry.name) else { return false }
            let modes = entry.mode
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            return modes.contains { $0 == "n" || $0 == "native" }
        }
    }

    /// Returns whether an override already names the requested DLL, preserving user intent.
    static func hasExplicitOverride(_ module: String, in overrides: String?) -> Bool {
        guard let overrides, !overrides.isEmpty else { return false }
        return parseOverrideEntries(overrides).contains { matchesOverride($0.name, module: module) }
    }

    static func allowsNativeFirst(_ module: String, in overrides: String?) -> Bool {
        parseOverrideEntries(overrides ?? "").filter { matchesOverride($0.name, module: module) }.allSatisfy { entry in
            let first = entry.mode.split(separator: ",", omittingEmptySubsequences: false).first?
                .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return first == "n" || first == "native"
        }
    }

    static func applyingLocalWrappers(_ modules: [String], to defaults: String?, explicit: String?) -> String? {
        guard !modules.isEmpty else { return defaults }
        // Remove only graphics-backend defaults for these DLLs. User overrides are merged separately.
        let remaining = parseOverrideEntries(defaults ?? "").filter { entry in
            !modules.contains { matchesOverride(entry.name, module: $0) }
        }.map { "\($0.name)=\($0.mode)" }
        let wrappers = modules.filter { !hasExplicitOverride($0, in: explicit) }.map { "\($0)=n,b" }
        let result = (remaining + wrappers).joined(separator: ";")
        return result.isEmpty ? nil : result
    }

    private static func matchesOverride(_ name: String, module: String) -> Bool {
        var basename = name.lowercased().split(whereSeparator: { $0 == "\\" || $0 == "/" }).last ?? ""
        if basename.hasPrefix("*") { basename = basename.dropFirst() }
        if basename.hasSuffix(".dll") { basename = basename.dropLast(4) }
        return basename == module.lowercased()
    }

    /// Append a new entry without changing the order of existing (possibly conflicting) overrides.
    static func mergeDLLOverrides(_ base: String?, appending extra: String) -> String {
        guard let base, !base.isEmpty else { return extra }
        return base + (base.hasSuffix(";") ? "" : ";") + extra
    }

    private static func parseOverrideEntries(_ overrides: String) -> [(name: String, mode: String)] {
        overrides
            .split(separator: ";", omittingEmptySubsequences: true)
            .flatMap { rawItem -> [(name: String, mode: String)] in
                let item = rawItem.trimmingCharacters(in: .whitespacesAndNewlines)
                guard let eqIndex = item.firstIndex(of: "=") else { return [] }
                let rawNames = item[..<eqIndex]
                let mode = String(item[item.index(after: eqIndex)...])
                return rawNames
                    .split(separator: ",")
                    .map { (name: $0.trimmingCharacters(in: .whitespacesAndNewlines), mode: mode) }
            }
    }

    private static func isWinMMEntryName(_ name: String) -> Bool {
        matchesOverride(name, module: "winmm")
    }

    // MARK: - 容器部署

    private static func hasMarker(_ marker: Data, in data: Data) -> Bool {
        let end = bridgeMarkerOffset + marker.count
        guard data.count >= end else { return false }
        let start = data.startIndex.advanced(by: bridgeMarkerOffset)
        return data[start..<start.advanced(by: marker.count)] == marker
    }

    private static func hasMarker(_ marker: Data, at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(bridgeMarkerOffset))) != nil else { return false }
        return (try? handle.read(upToCount: marker.count)) == marker
    }

    private static func isNativeWinMMDLL(_ url: URL, excludingMarker: Data? = nil) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        do {
            // 单次读取前 0x60 字节同时覆盖 DOS 头、builtin marker 与自有桥接标记
            let readCount = excludingMarker.map { max(0x50, bridgeMarkerOffset + $0.count) } ?? 0x50
            guard let dos = try handle.read(upToCount: readCount),
                  dos.count >= 0x50,
                  try readUInt16(dos, at: 0) == 0x5A4D,
                  !hasBuiltinMarker(in: dos)
            else { return false }
            if let excludingMarker, hasMarker(excludingMarker, in: dos) {
                return false
            }
            let pe = try readUInt32(dos, at: 0x3C)
            guard pe >= 0x50 else { return false }
            try handle.seek(toOffset: UInt64(pe))
            guard let coff = try handle.read(upToCount: 26),
                  try readUInt32(coff, at: 0) == 0x0000_4550,
                  try readUInt16(coff, at: 22) & 0x2000 != 0
            else { return false }
            let machine = try readUInt16(coff, at: 4)
            let magic = try readUInt16(coff, at: 24)
            return BridgeArchitecture.allCases.contains { $0.machine == machine && $0.optionalHeaderMagic == magic }
        } catch {
            return false
        }
    }

    private struct Deployment {
        let winmm: URL
        let winmb: URL
        let artifacts: CachedArtifacts
    }

    /// Deploy only inside the selected, initialized bottle. Preflight both architectures before
    /// changing either one; leave an existing user-installed system WinMM alone.
    static func ensureBridgeDeployed(
        inBottle bottleURL: URL,
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder
    ) throws {
        deployLock.lock()
        defer { deployLock.unlock() }

        let root = bottleURL.standardizedFileURL.resolvingSymlinksInPath()
        let drive = root.appending(path: "drive_c", directoryHint: .notDirectory)
        let windows = drive.appending(path: "windows", directoryHint: .notDirectory)
        for directory in [drive, windows] {
            guard try itemType(at: directory) == .typeDirectory else {
                throw BridgeError.unsafePath(directory.lastPathComponent)
            }
        }

        let wineLib = libraryFolder.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
        var foundSystemDirectory = false
        var deployments: [Deployment] = []
        for arch in BridgeArchitecture.allCases {
            let directory = windows.appending(path: arch.containerWindowsSubdir, directoryHint: .notDirectory)
            guard let type = try itemType(at: directory) else { continue }
            guard type == .typeDirectory else { throw BridgeError.unsafePath(arch.containerWindowsSubdir) }
            foundSystemDirectory = true

            let names = try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
            let winmm = try slot(named: targetModuleName, in: directory, entries: names)
            if try itemType(at: winmm) != nil,
               !Wine.carriesBuiltinMarker(winmm), !hasMarker(bridgeMarker, at: winmm) {
                guard isNativeWinMMDLL(winmm) else { throw BridgeError.unsafePath(targetModuleName) }
                Logger.wineKit.info(
                    "Keeping existing system WinMM in \(arch.containerWindowsSubdir, privacy: .public)"
                )
                continue
            }

            let winmb = try slot(named: backedModuleName, in: directory, entries: names)
            if try itemType(at: winmb) != nil, !hasMarker(backedMarker, at: winmb) {
                throw BridgeError.unsafePath(backedModuleName)
            }

            let source = wineLib.appending(path: arch.runtimeArchFolder).appending(path: targetModuleName)
            guard try itemType(at: source) == .typeRegular else {
                throw BridgeError.missingSourceDLL("\(arch.runtimeArchFolder)/\(targetModuleName)")
            }
            let artifacts = try loadOrBuildArtifacts(for: arch, sourceURL: source)
            deployments.append(Deployment(winmm: winmm, winmb: winmb, artifacts: artifacts))
        }
        guard foundSystemDirectory else { throw BridgeError.missingSystemDirectory }

        for deployment in deployments {
            try install(deployment)
        }
    }

    private static func itemType(at url: URL) throws -> FileAttributeType? {
        var metadata = stat()
        let path = url.path(percentEncoded: false)
        guard lstat(path, &metadata) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        switch metadata.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFREG): return .typeRegular
        case mode_t(S_IFDIR): return .typeDirectory
        case mode_t(S_IFLNK): return .typeSymbolicLink
        default: return .typeUnknown
        }
    }

    private static func slot(named name: String, in directory: URL, entries: [String]) throws -> URL {
        let matches = entries.filter { $0.lowercased() == name }
        guard matches.count <= 1 else { throw BridgeError.unsafePath(name) }
        let url = directory.appending(path: matches.first ?? name, directoryHint: .notDirectory)
        if let type = try itemType(at: url), type != .typeRegular {
            throw BridgeError.unsafePath(name)
        }
        return url
    }

    private static func loadOrBuildArtifacts(
        for arch: BridgeArchitecture,
        sourceURL: URL
    ) throws -> CachedArtifacts {
        let sourcePath = sourceURL.standardizedFileURL.path(percentEncoded: false)
        let attrs = try? FileManager.default.attributesOfItem(atPath: sourcePath)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? -1
        let mtime = attrs?[.modificationDate] as? Date
        let key = CacheKey(sourcePath: sourcePath, fileSize: fileSize, modificationTime: mtime)

        if let cached = cacheLock.withLock({ $0[key] }) {
            return cached
        }

        let sourceData = try Data(contentsOf: sourceURL)
        guard hasBuiltinMarker(in: sourceData) else {
            throw BridgeError.sourceNotBuiltin("\(arch.runtimeArchFolder)/\(targetModuleName)")
        }
        let layout = try PEExportLayout(data: sourceData)
        guard layout.architecture == arch else {
            throw BridgeError.malformedPE("unexpected architecture in \(arch.runtimeArchFolder)")
        }
        let exports = try parseSourceExports(from: sourceData, layout: layout)
        let winmbData = try makeBackedWinMBData(from: sourceData, layout: layout)
        let bridgeData = try buildBridgeDLL(architecture: arch, sourceExports: exports)
        let artifacts = CachedArtifacts(winmbData: winmbData, bridgeData: bridgeData)

        cacheLock.withLock { $0[key] = artifacts }
        return artifacts
    }

    private static func install(_ deployment: Deployment) throws {
        let fileManager = FileManager.default
        let winmb = deployment.winmb
        let winmm = deployment.winmm
        let previousWinMB = try readManagedFile(winmb, marker: backedMarker)
        let previousWinMM = try readManagedFile(winmm, marker: bridgeMarker, allowBuiltin: true)
        let stagedWinMB = try stage(deployment.artifacts.winmbData, replacing: previousWinMB, at: winmb)
        defer { if let stagedWinMB { try? fileManager.removeItem(at: stagedWinMB) } }
        let stagedWinMM = try stage(deployment.artifacts.bridgeData, replacing: previousWinMM, at: winmm)
        defer { if let stagedWinMM { try? fileManager.removeItem(at: stagedWinMM) } }

        // Publish the backing implementation first. If publishing the bridge fails, put the
        // old backing file back when one existed; an unused new file is safe to retry in place.
        var backup: URL?
        if stagedWinMB != nil, stagedWinMM != nil, let previousWinMB {
            backup = try stage(previousWinMB, replacing: nil, at: winmb)
        }
        defer { if let backup { try? fileManager.removeItem(at: backup) } }
        if let stagedWinMB { try fileManager.moveIntoPlace(stagedWinMB, over: winmb) }
        do {
            if let stagedWinMM { try fileManager.moveIntoPlace(stagedWinMM, over: winmm) }
        } catch {
            if let backupURL = backup {
                do {
                    try fileManager.moveIntoPlace(backupURL, over: winmb)
                } catch {
                    backup = nil // Retain the backup for recovery if the rollback itself failed.
                    Logger.wineKit.error("Could not restore the previous WinMM backing DLL: \(error.localizedDescription)")
                }
            }
            throw error
        }
    }

    private static func readManagedFile(_ url: URL, marker: Data, allowBuiltin: Bool = false) throws -> Data? {
        guard let type = try itemType(at: url) else { return nil }
        guard type == .typeRegular else { throw BridgeError.unsafePath(url.lastPathComponent) }
        let data = try Data(contentsOf: url)
        guard hasMarker(marker, in: data) || (allowBuiltin && hasBuiltinMarker(in: data)) else {
            throw BridgeError.unsafePath(url.lastPathComponent)
        }
        return data
    }

    private static func stage(_ data: Data, replacing previous: Data?, at destination: URL) throws -> URL? {
        guard data != previous else { return nil }
        let fileManager = FileManager.default
        let tempURL = fileManager.uniqueTempURL(beside: destination)
        do {
            try data.write(to: tempURL, options: .withoutOverwriting)
            return tempURL
        } catch {
            try? fileManager.removeItem(at: tempURL)
            throw error
        }
    }

    // MARK: - PE 读取与 winmb.dll 生成

    private static func hasBuiltinMarker(in data: Data) -> Bool {
        let end = 0x40 + Wine.builtinMarker.count
        guard data.count >= end else { return false }
        return data[(data.startIndex + 0x40) ..< (data.startIndex + end)] == Wine.builtinMarker
    }

    /// 解析 Wine `winmm.dll` 的导出目录信息（命名导出与无名序号导出）。
    private static func parseSourceExports(from data: Data, layout: PEExportLayout) throws -> SourceExports {
        let exportDir = layout.exportDirectoryOffset

        let ordinalBase = try readUInt32(data, at: exportDir + 16)
        let functionCount = try readUInt32(data, at: exportDir + 20)
        let nameCount = try readUInt32(data, at: exportDir + 24)
        let funcsRVA = try readUInt32(data, at: exportDir + 28)
        let namesRVA = try readUInt32(data, at: exportDir + 32)
        let ordsRVA = try readUInt32(data, at: exportDir + 36)

        guard functionCount > 0, functionCount <= UInt32(UInt16.max), nameCount <= UInt32(UInt16.max),
              UInt64(ordinalBase) + UInt64(functionCount) - 1 <= UInt64(UInt16.max)
        else { throw BridgeError.exportCountOverflow }

        let funcsOffset = try layout.fileOffset(of: Int(funcsRVA), length: Int(functionCount) * 4)
        let namesOffset = nameCount > 0 ? try layout.fileOffset(of: Int(namesRVA), length: Int(nameCount) * 4) : 0
        let ordsOffset = nameCount > 0 ? try layout.fileOffset(of: Int(ordsRVA), length: Int(nameCount) * 2) : 0

        var namedExports: [NamedExport] = []
        namedExports.reserveCapacity(Int(nameCount))
        var namedOrdinalIndices: Set<UInt16> = []

        for index in 0 ..< Int(nameCount) {
            let nameRVA = try readUInt32(data, at: namesOffset + index * 4)
            let ordIndex = try readUInt16(data, at: ordsOffset + index * 2)
            guard UInt32(ordIndex) < functionCount else {
                throw BridgeError.malformedPE("name ordinal \(ordIndex) out of bounds")
            }
            let nameOffset = try layout.fileOffset(of: Int(nameRVA))
            let name = try readASCIIZString(data, at: nameOffset)
            namedExports.append(NamedExport(name: name, ordinalIndex: ordIndex))
            namedOrdinalIndices.insert(ordIndex)
        }

        var nonameOrdinalIndices: [UInt16] = []
        for idx in 0 ..< Int(functionCount) {
            let funcRVA = try readUInt32(data, at: funcsOffset + idx * 4)
            let ordIndex = UInt16(idx)
            if funcRVA != 0 && !namedOrdinalIndices.contains(ordIndex) {
                nonameOrdinalIndices.append(ordIndex)
            }
        }

        return SourceExports(
            ordinalBase: ordinalBase,
            functionCount: functionCount,
            namedExports: namedExports,
            nonameOrdinalIndices: nonameOrdinalIndices
        )
    }

    /// 基于运行库内置 `winmm.dll` 生成 `winmb.dll`：剥离 builtin 标记并将导出模块名改为 `winmb.dll`。
    private static func makeBackedWinMBData(from sourceData: Data, layout: PEExportLayout) throws -> Data {
        var output = sourceData
        let markerRange = (output.startIndex + 0x40) ..< (output.startIndex + 0x50)
        output.replaceSubrange(markerRange, with: Wine.strippedDosStubBytes)
        let ownershipOffset = output.startIndex + bridgeMarkerOffset
        output.replaceSubrange(ownershipOffset ..< ownershipOffset + backedMarker.count, with: backedMarker)

        let moduleNameRVA = try readUInt32(output, at: layout.exportDirectoryOffset + 12)
        let moduleNameOffset = try layout.fileOffset(of: Int(moduleNameRVA), length: targetModuleName.utf8.count + 1)
        let existingModuleName = try readASCIIZString(output, at: moduleNameOffset)

        guard existingModuleName.lowercased() == targetModuleName,
              backedModuleName.utf8.count == targetModuleName.utf8.count
        else {
            throw BridgeError.unexpectedExportModuleName(existingModuleName)
        }

        let replacementBytes = Array(backedModuleName.utf8)
        let nameRange = (output.startIndex + moduleNameOffset) ..<
            (output.startIndex + moduleNameOffset + replacementBytes.count)
        output.replaceSubrange(nameRange, with: replacementBytes)
        return output
    }

    // MARK: - PE32 / PE32+ 兼容桥接 DLL 构造

    /// 动态构造最小化 Native PE32 (`.x86`) 或 PE32+ (`.x64`) `winmm.dll` 桥接镜像。
    private static func buildBridgeDLL(
        architecture: BridgeArchitecture,
        sourceExports: SourceExports
    ) throws -> Data {
        let existingNames = Set(sourceExports.namedExports.map(\.name))
        let extraStubs = legacyStubExports.filter { !existingNames.contains($0.name) }

        let baseFuncCount = Int(sourceExports.functionCount)
        let totalFunctions = baseFuncCount + extraStubs.count
        guard totalFunctions <= Int(UInt16.max), Int(sourceExports.ordinalBase) + totalFunctions - 1 <= Int(UInt16.max) else {
            throw BridgeError.exportCountOverflow
        }

        let textRVA: UInt32 = 0x1000
        let textRawOffset: UInt32 = 0x0200
        let textRawSize: UInt32 = 0x0200
        let edataRVA: UInt32 = 0x2000
        let edataRawOffset: UInt32 = 0x0400

        // 1. 构建 .text 节：0x00 为 DllMain (返回 TRUE=1)，0x10 起为各遗留符号的空桩函数 (返回 0)
        var textBytes = Data()
        switch architecture {
        case .x86:
            // mov eax, 1; ret 0x0C
            textBytes.append(contentsOf: [0xB8, 0x01, 0x00, 0x00, 0x00, 0xC2, 0x0C, 0x00])
        case .x64:
            // mov eax, 1; ret
            textBytes.append(contentsOf: [0xB8, 0x01, 0x00, 0x00, 0x00, 0xC3])
        }
        padTo(&textBytes, multiple: 16)

        var stubRVAForStackBytes: [UInt16: UInt32] = [:]
        var stubEntryRVAs: [UInt32] = []
        stubEntryRVAs.reserveCapacity(extraStubs.count)

        for stub in extraStubs {
            let stackKey: UInt16 = architecture == .x64 ? 0 : stub.x86StackBytes
            if let existingRVA = stubRVAForStackBytes[stackKey] {
                stubEntryRVAs.append(existingRVA)
                continue
            }

            let entryRVA = textRVA + UInt32(textBytes.count)
            if architecture == .x64 || stackKey == 0 {
                // xor eax, eax; ret
                textBytes.append(contentsOf: [0x31, 0xC0, 0xC3])
            } else {
                // xor eax, eax; ret imm16
                textBytes.append(contentsOf: [
                    0x31, 0xC0, 0xC2,
                    UInt8(stackKey & 0xFF),
                    UInt8((stackKey >> 8) & 0xFF)
                ])
            }
            padTo(&textBytes, multiple: 16)
            stubRVAForStackBytes[stackKey] = entryRVA
            stubEntryRVAs.append(entryRVA)
        }

        let textVirtualSize = UInt32(textBytes.count)
        guard textVirtualSize <= textRawSize else {
            throw BridgeError.malformedPE("bridge .text section exceeded \(textRawSize) bytes")
        }
        var paddedTextSection = textBytes
        padTo(&paddedTextSection, multiple: Int(textRawSize))

        // 2. 构建 .edata 节（导出目录 + EAT + ENT + EOT + 符号与转发字符串）
        var allNamedEntries = sourceExports.namedExports
        for (offset, stub) in extraStubs.enumerated() {
            allNamedEntries.append(NamedExport(name: stub.name, ordinalIndex: UInt16(baseFuncCount + offset)))
        }
        // Windows / Wine GetProcAddress 使用基于 ASCII 字节序的二分查找，必须严格按 UTF-8/ASCII 字节升序排列
        allNamedEntries.sort { $0.name.utf8.lexicographicallyPrecedes($1.name.utf8) }

        let exportDirSize = 40
        let eatOffset = exportDirSize
        let entOffset = eatOffset + totalFunctions * 4
        let eotOffset = entOffset + allNamedEntries.count * 4
        let stringsOffset = alignUp(eotOffset + allNamedEntries.count * 2, to: 4)

        var edataBytes = Data(repeating: 0, count: stringsOffset)

        func appendASCIIZ(_ value: String) -> UInt32 {
            let rva = edataRVA + UInt32(edataBytes.count)
            edataBytes.append(contentsOf: value.utf8)
            edataBytes.append(0)
            return rva
        }

        let dllNameRVA = appendASCIIZ(targetModuleName)

        // 记录原始序号索引对应的首选导出名，用于生成 winmb.<Name> 转发字符串
        var firstNameByOrdinal: [UInt16: String] = [:]
        for entry in sourceExports.namedExports where firstNameByOrdinal[entry.ordinalIndex] == nil {
            firstNameByOrdinal[entry.ordinalIndex] = entry.name
        }

        var eatRVAs = [UInt32](repeating: 0, count: totalFunctions)
        for ordIndex in firstNameByOrdinal.keys.sorted() {
            if let funcName = firstNameByOrdinal[ordIndex] {
                eatRVAs[Int(ordIndex)] = appendASCIIZ("\(backedModuleStem).\(funcName)")
            }
        }
        for ordIndex in sourceExports.nonameOrdinalIndices {
            let actualOrdinal = sourceExports.ordinalBase + UInt32(ordIndex)
            eatRVAs[Int(ordIndex)] = appendASCIIZ("\(backedModuleStem).#\(actualOrdinal)")
        }
        for (offset, entryRVA) in stubEntryRVAs.enumerated() {
            eatRVAs[baseFuncCount + offset] = entryRVA
        }

        // 写入 EAT
        for (idx, rva) in eatRVAs.enumerated() {
            writeUInt32(&edataBytes, at: eatOffset + idx * 4, value: rva)
        }

        // 写入 ENT 与 EOT
        for (idx, entry) in allNamedEntries.enumerated() {
            let nameRVA = appendASCIIZ(entry.name)
            writeUInt32(&edataBytes, at: entOffset + idx * 4, value: nameRVA)
            writeUInt16(&edataBytes, at: eotOffset + idx * 2, value: entry.ordinalIndex)
        }

        // 填写 IMAGE_EXPORT_DIRECTORY (40 字节)
        writeUInt32(&edataBytes, at: 12, value: dllNameRVA)
        writeUInt32(&edataBytes, at: 16, value: sourceExports.ordinalBase)
        writeUInt32(&edataBytes, at: 20, value: UInt32(totalFunctions))
        writeUInt32(&edataBytes, at: 24, value: UInt32(allNamedEntries.count))
        writeUInt32(&edataBytes, at: 28, value: edataRVA + UInt32(eatOffset))
        writeUInt32(&edataBytes, at: 32, value: edataRVA + UInt32(entOffset))
        writeUInt32(&edataBytes, at: 36, value: edataRVA + UInt32(eotOffset))

        // Code and export RVAs are position independent. Supply an ABSOLUTE-only relocation
        // block so the loader can still place the DLL away from its preferred image base.
        let exportSize = UInt32(edataBytes.count)
        padTo(&edataBytes, multiple: 4)
        let relocOffset = edataBytes.count
        let relocSize: UInt32 = 12
        edataBytes.append(Data(repeating: 0, count: Int(relocSize)))
        writeUInt32(&edataBytes, at: relocOffset, value: textRVA)
        writeUInt32(&edataBytes, at: relocOffset + 4, value: relocSize)

        let edataVirtualSize = UInt32(edataBytes.count)
        let edataRawSize = UInt32(alignUp(edataBytes.count, to: 0x0200))
        var paddedEdataSection = edataBytes
        padTo(&paddedEdataSection, multiple: 0x0200)

        let sizeOfImage = edataRVA + UInt32(alignUp(Int(edataVirtualSize), to: 0x1000))
        let sizeOfHeaders: UInt32 = 0x0200

        // 3. 构建 DOS Header + NT Headers + Section Headers
        var headers = Data(repeating: 0, count: Int(sizeOfHeaders))
        // MZ 签名与 e_lfanew = 0x80
        headers[0] = 0x4D
        headers[1] = 0x5A
        writeUInt32(&headers, at: 0x3C, value: 0x80)
        // 写入标准 DOS stub 与 Galvados 自有桥接标记（0x50..<0x60）
        headers.replaceSubrange(0x40 ..< 0x50, with: Wine.strippedDosStubBytes)
        headers.replaceSubrange(bridgeMarkerOffset ..< (bridgeMarkerOffset + bridgeMarker.count), with: bridgeMarker)

        var cursor = 0x80
        // PE 签名 "PE\0\0"
        writeUInt32(&headers, at: cursor, value: 0x0000_4550)
        cursor += 4

        let is64 = (architecture == .x64)
        let optionalHeaderSize: UInt16 = is64 ? 240 : 224
        let fileCharacteristics: UInt16 = is64 ? 0x2022 : 0x2102

        // IMAGE_FILE_HEADER (20 字节)
        writeUInt16(&headers, at: cursor, value: architecture.machine)
        writeUInt16(&headers, at: cursor + 2, value: 2) // NumberOfSections
        writeUInt16(&headers, at: cursor + 16, value: optionalHeaderSize)
        writeUInt16(&headers, at: cursor + 18, value: fileCharacteristics)
        cursor += 20

        // IMAGE_OPTIONAL_HEADER
        let optStart = cursor
        writeUInt16(&headers, at: optStart, value: is64 ? 0x020B : 0x010B)
        headers[optStart + 2] = 14 // MajorLinkerVersion
        headers[optStart + 3] = 0
        writeUInt32(&headers, at: optStart + 4, value: textRawSize) // SizeOfCode
        writeUInt32(&headers, at: optStart + 8, value: edataRawSize) // SizeOfInitializedData
        writeUInt32(&headers, at: optStart + 16, value: textRVA) // AddressOfEntryPoint
        writeUInt32(&headers, at: optStart + 20, value: textRVA) // BaseOfCode
        if !is64 {
            writeUInt32(&headers, at: optStart + 24, value: edataRVA) // BaseOfData
            writeUInt32(&headers, at: optStart + 28, value: 0x1000_0000) // ImageBase (32-bit)
        } else {
            writeUInt64(&headers, at: optStart + 24, value: 0x0000_0001_8000_0000) // ImageBase (64-bit)
        }
        writeUInt32(&headers, at: optStart + 32, value: 0x1000) // SectionAlignment
        writeUInt32(&headers, at: optStart + 36, value: 0x0200) // FileAlignment
        writeUInt16(&headers, at: optStart + 40, value: 6) // MajorOperatingSystemVersion
        writeUInt16(&headers, at: optStart + 48, value: 6) // MajorSubsystemVersion
        writeUInt32(&headers, at: optStart + 56, value: sizeOfImage) // SizeOfImage
        writeUInt32(&headers, at: optStart + 60, value: sizeOfHeaders) // SizeOfHeaders
        writeUInt16(&headers, at: optStart + 68, value: 2) // Subsystem: IMAGE_SUBSYSTEM_WINDOWS_GUI
        writeUInt16(&headers, at: optStart + 70, value: 0x0140) // DYNAMIC_BASE | NX_COMPAT

        if !is64 {
            writeUInt32(&headers, at: optStart + 72, value: 0x0010_0000) // SizeOfStackReserve
            writeUInt32(&headers, at: optStart + 76, value: 0x1000) // SizeOfStackCommit
            writeUInt32(&headers, at: optStart + 80, value: 0x0010_0000) // SizeOfHeapReserve
            writeUInt32(&headers, at: optStart + 84, value: 0x1000) // SizeOfHeapCommit
        } else {
            writeUInt64(&headers, at: optStart + 72, value: 0x0010_0000) // SizeOfStackReserve
            writeUInt64(&headers, at: optStart + 80, value: 0x1000) // SizeOfStackCommit
            writeUInt64(&headers, at: optStart + 88, value: 0x0010_0000) // SizeOfHeapReserve
            writeUInt64(&headers, at: optStart + 96, value: 0x1000) // SizeOfHeapCommit
        }
        let directories = optStart + (is64 ? 112 : 96)
        writeUInt32(&headers, at: directories - 4, value: 16) // NumberOfRvaAndSizes
        writeUInt32(&headers, at: directories, value: edataRVA)
        writeUInt32(&headers, at: directories + 4, value: exportSize)
        writeUInt32(&headers, at: directories + 40, value: edataRVA + UInt32(relocOffset))
        writeUInt32(&headers, at: directories + 44, value: relocSize)
        cursor += Int(optionalHeaderSize)

        // Section 1: .text
        writeSectionHeader(
            into: &headers,
            at: cursor,
            name: ".text",
            virtualSize: textVirtualSize,
            virtualAddress: textRVA,
            rawSize: textRawSize,
            rawOffset: textRawOffset,
            characteristics: 0x6000_0020
        )
        cursor += 40

        // Section 2: .edata
        writeSectionHeader(
            into: &headers,
            at: cursor,
            name: ".edata",
            virtualSize: edataVirtualSize,
            virtualAddress: edataRVA,
            rawSize: edataRawSize,
            rawOffset: edataRawOffset,
            characteristics: 0x4000_0040
        )

        var image = Data()
        image.reserveCapacity(headers.count + paddedTextSection.count + paddedEdataSection.count)
        image.append(headers)
        image.append(paddedTextSection)
        image.append(paddedEdataSection)
        return image
    }

    // MARK: - 底层 PE 解析与字节写入辅助

    private struct PEExportLayout {
        struct Section {
            let virtualAddress: Int
            let rawSize: Int
            let rawPointer: Int
        }

        private let sections: [Section]
        let architecture: BridgeArchitecture
        let exportDirectoryOffset: Int

        init(data: Data) throws {
            let peHeader = Int(try WineWinMMBridge.readUInt32(data, at: 0x3C))
            guard peHeader >= WineWinMMBridge.bridgeMarkerOffset + WineWinMMBridge.backedMarker.count,
                  try WineWinMMBridge.readUInt16(data, at: 0) == 0x5A4D,
                  try WineWinMMBridge.readUInt32(data, at: peHeader) == 0x0000_4550,
                  try WineWinMMBridge.readUInt16(data, at: peHeader + 22) & 0x2000 != 0
            else { throw BridgeError.malformedPE("invalid PE DLL header") }
            let machine = try WineWinMMBridge.readUInt16(data, at: peHeader + 4)
            let sectionCount = Int(try WineWinMMBridge.readUInt16(data, at: peHeader + 6))
            let optionalHeaderSize = Int(try WineWinMMBridge.readUInt16(data, at: peHeader + 20))
            let optionalHeader = peHeader + 24
            let magic = try WineWinMMBridge.readUInt16(data, at: optionalHeader)
            guard let arch = BridgeArchitecture.allCases.first(where: {
                $0.machine == machine && $0.optionalHeaderMagic == magic
            }) else { throw BridgeError.malformedPE("unsupported architecture") }

            let directoryStart = arch == .x86 ? 96 : 112
            guard optionalHeaderSize >= directoryStart + 8,
                  try WineWinMMBridge.readUInt32(data, at: optionalHeader + directoryStart - 4) > 0
            else { throw BridgeError.malformedPE("missing PE data directories") }
            let exportRVA = Int(try WineWinMMBridge.readUInt32(data, at: optionalHeader + directoryStart))
            guard exportRVA != 0 else { throw BridgeError.malformedPE("missing export directory") }

            let sectionTable = optionalHeader + optionalHeaderSize
            guard sectionTable + sectionCount * 40 <= data.count else {
                throw BridgeError.malformedPE("truncated section table")
            }
            var parsedSections: [Section] = []
            for index in 0 ..< sectionCount {
                let entry = sectionTable + index * 40
                let va = Int(try WineWinMMBridge.readUInt32(data, at: entry + 12))
                let size = Int(try WineWinMMBridge.readUInt32(data, at: entry + 16))
                let pointer = Int(try WineWinMMBridge.readUInt32(data, at: entry + 20))
                guard pointer + size <= data.count else { throw BridgeError.malformedPE("truncated PE section") }
                parsedSections.append(Section(virtualAddress: va, rawSize: size, rawPointer: pointer))
            }
            architecture = arch
            sections = parsedSections
            exportDirectoryOffset = try Self.fileOffset(of: exportRVA, length: 40, in: parsedSections)
        }

        func fileOffset(of rva: Int, length: Int = 1) throws -> Int {
            try Self.fileOffset(of: rva, length: length, in: sections)
        }

        private static func fileOffset(of rva: Int, length: Int, in sections: [Section]) throws -> Int {
            for section in sections {
                let offset = rva - section.virtualAddress
                if offset >= 0, offset + length <= section.rawSize {
                    return section.rawPointer + offset
                }
            }
            throw BridgeError.malformedPE("RVA 0x\(String(rva, radix: 16)) has no file data")
        }
    }

    private static func writeSectionHeader(
        into data: inout Data,
        at offset: Int,
        name: String,
        virtualSize: UInt32,
        virtualAddress: UInt32,
        rawSize: UInt32,
        rawOffset: UInt32,
        characteristics: UInt32
    ) {
        let nameBytes = Array(name.utf8.prefix(8))
        for (idx, byte) in nameBytes.enumerated() {
            data[data.startIndex + offset + idx] = byte
        }
        writeUInt32(&data, at: offset + 8, value: virtualSize)
        writeUInt32(&data, at: offset + 12, value: virtualAddress)
        writeUInt32(&data, at: offset + 16, value: rawSize)
        writeUInt32(&data, at: offset + 20, value: rawOffset)
        writeUInt32(&data, at: offset + 36, value: characteristics)
    }

    private static func readUInt16(_ data: Data, at offset: Int) throws -> UInt16 {
        guard offset >= 0, offset + 2 <= data.count else {
            throw BridgeError.malformedPE("offset \(offset) out of bounds for UInt16")
        }
        let idx = data.startIndex + offset
        return UInt16(data[idx]) | (UInt16(data[idx + 1]) << 8)
    }

    private static func readUInt32(_ data: Data, at offset: Int) throws -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else {
            throw BridgeError.malformedPE("offset \(offset) out of bounds for UInt32")
        }
        let idx = data.startIndex + offset
        return UInt32(data[idx])
            | (UInt32(data[idx + 1]) << 8)
            | (UInt32(data[idx + 2]) << 16)
            | (UInt32(data[idx + 3]) << 24)
    }

    private static func readASCIIZString(_ data: Data, at offset: Int) throws -> String {
        guard offset >= 0, offset < data.count else {
            throw BridgeError.malformedPE("string offset \(offset) out of bounds")
        }
        var cursor = data.startIndex + offset
        while cursor < data.endIndex, data[cursor] != 0 {
            cursor += 1
        }
        guard cursor < data.endIndex else {
            throw BridgeError.malformedPE("unterminated ASCII string at \(offset)")
        }
        return String(decoding: data[(data.startIndex + offset) ..< cursor], as: UTF8.self)
    }

    private static func writeUInt16(_ data: inout Data, at offset: Int, value: UInt16) {
        let idx = data.startIndex + offset
        data[idx] = UInt8(value & 0xFF)
        data[idx + 1] = UInt8((value >> 8) & 0xFF)
    }

    private static func writeUInt32(_ data: inout Data, at offset: Int, value: UInt32) {
        let idx = data.startIndex + offset
        data[idx] = UInt8(value & 0xFF)
        data[idx + 1] = UInt8((value >> 8) & 0xFF)
        data[idx + 2] = UInt8((value >> 16) & 0xFF)
        data[idx + 3] = UInt8((value >> 24) & 0xFF)
    }

    private static func writeUInt64(_ data: inout Data, at offset: Int, value: UInt64) {
        writeUInt32(&data, at: offset, value: UInt32(value & 0xFFFF_FFFF))
        writeUInt32(&data, at: offset + 4, value: UInt32((value >> 32) & 0xFFFF_FFFF))
    }

    private static func alignUp(_ value: Int, to alignment: Int) -> Int {
        guard alignment > 0 else { return value }
        return (value + alignment - 1) & ~(alignment - 1)
    }

    private static func padTo(_ data: inout Data, multiple: Int) {
        let target = alignUp(data.count, to: multiple)
        if target > data.count {
            data.append(Data(repeating: 0, count: target - data.count))
        }
    }
}
