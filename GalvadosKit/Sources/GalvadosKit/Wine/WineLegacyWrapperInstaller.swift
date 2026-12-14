import Darwin
import Foundation
import os

/// Installs only upstream graphics wrappers identified from the selected executable's static imports.
public enum WineLegacyWrapperInstaller {
    public struct Plan: Equatable, Sendable {
        public enum Target: Equatable, Sendable {
            case directDraw, direct3D8, direct3D8And9, direct3D9
        }

        public let target: Target

        public var wrapper: WineLegacyGraphicsCompatibility.Wrapper {
            switch target {
            case .directDraw: .cncDDraw
            case .direct3D8, .direct3D8And9, .direct3D9: .dxWrapper
            }
        }

        var modules: [String] {
            switch target {
            case .directDraw: ["ddraw"]
            case .direct3D8: ["d3d8"]
            case .direct3D9: ["d3d9"]
            case .direct3D8And9: ["d3d8", "d3d9"]
            }
        }
    }

    public enum Scan: Equatable, Sendable {
        case installed
        case noMatch
        case install(Plan)
    }

    public enum Failure: Error, Equatable {
        case folderMismatch, filesConflict, executableChanged, incompatibleOverrides, invalidDownload, gameInUse
        case managedFilesChanged, removalIncomplete
    }

    private static let wrapperNames: Set<String> = [
        "ddraw.dll", "ddraw.ini", "d3d8.dll", "d3d9.dll", "d3dimm.dll", "dgvoodoo.conf", "dgvoodoo2.conf",
        "dxwrapper.dll", "dxwrapper.ini", "d3d8.ini", "d3d9.ini"
    ]

    @concurrent public static func scan(executable: URL, overrides: String?) async throws -> Scan {
        try inspect(executable.standardizedFileURL, overrides: overrides)
    }

    private static let newerGraphics: Set<String> = [
        "d2d1.dll", "d3d10.dll", "d3d10_1.dll", "d3d11.dll", "d3d12.dll", "dxgi.dll", "opengl32.dll", "vulkan-1.dll"
    ]
    private static let legacyGraphics: Set<String> = ["ddraw.dll", "d3dimm.dll", "d3d8.dll", "d3d9.dll"]

    static func recommendation(machine: UInt16, imports: Set<String>) -> Plan? {
        // 固定版本的压缩包仅提供 32 位 x86 图形包装器 DLL，且排除新图形 API 或混合使用情况
        guard machine == 0x014c,
              !imports.contains("d3dimm.dll"),
              imports.isDisjoint(with: newerGraphics) else { return nil }
        let directDraw = imports.contains("ddraw.dll")
        let d3d8 = imports.contains("d3d8.dll")
        let d3d9 = imports.contains("d3d9.dll")
        guard !(directDraw && (d3d8 || d3d9)) else { return nil }
        if directDraw { return Plan(target: .directDraw) }
        if d3d8 { return Plan(target: d3d9 ? .direct3D8And9 : .direct3D8) }
        if d3d9 { return Plan(target: .direct3D9) }
        return nil
    }

    private static func inspect(_ executable: URL, overrides: String?) throws -> Scan {
        let values = try executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard executable.pathExtension.lowercased() == "exe",
              values.isRegularFile == true, values.isSymbolicLink != true else { return .noMatch }
        let directory = executable.deletingLastPathComponent()
        // 单次列举游戏目录并复用到 wrapper 检测、静态导入扫描与冲突判断
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )
        var regularFileNames = Set<String>()
        var allLowerNames = Set<String>()
        var regularEntriesByLowerName: [String: URL] = [:]
        for entry in entries {
            let lowerName = entry.lastPathComponent.lowercased()
            allLowerNames.insert(lowerName)
            let entryValues = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            if entryValues?.isRegularFile == true, entryValues?.isSymbolicLink != true {
                regularFileNames.insert(lowerName)
                regularEntriesByLowerName[lowerName] = entry
            }
        }
        let existing = WineLegacyGraphicsCompatibility.nativeDLLOverrides(fromRegularFileNames: regularFileNames)
        if !existing.isEmpty { return .installed }
        guard let pe = try? PEFile(url: executable), pe.architecture == .x32, pe.coffFileHeader.machine == 0x014c,
              let imports = try? pe.staticImports() else { return .noMatch }
        let combinedImports = mergedStaticImports(
            from: imports.dllNames,
            regularEntriesByLowerName: regularEntriesByLowerName
        )
        guard let plan = recommendation(machine: pe.coffFileHeader.machine, imports: combinedImports) else {
            return .noMatch
        }
        guard wrapperNames.isDisjoint(with: allLowerNames) else { throw Failure.filesConflict }
        guard plan.modules.allSatisfy({ WineWinMMBridge.allowsNativeFirst($0, in: overrides) }) else {
            throw Failure.incompatibleOverrides
        }
        return .install(plan)
    }

    private static func mergedStaticImports(
        from rootImports: Set<String>,
        regularEntriesByLowerName: [String: URL]
    ) -> Set<String> {
        // 若主程序自身已导入旧图形或新图形库，直接以主程序为准；否则进一步检查同目录直接静态导入的本地 x86 引擎 DLL
        guard rootImports.isDisjoint(with: legacyGraphics), rootImports.isDisjoint(with: newerGraphics) else {
            return rootImports
        }
        var combined = rootImports
        for importedName in rootImports where importedName.hasSuffix(".dll")
            && !importedName.contains("\\") && !importedName.contains(":") {
            guard let entry = regularEntriesByLowerName[importedName],
                  let pe = try? PEFile(url: entry), pe.architecture == .x32, pe.coffFileHeader.machine == 0x014c,
                  let dependency = try? pe.staticImports() else { continue }
            combined.formUnion(dependency.dllNames)
        }
        return combined
    }

    /// 检查游戏可执行文件同级目录是否存在任意已识别或未受管的图形包装器文件
    public static func hasExistingWrapperFiles(beside executable: URL) -> Bool {
        let directory = executable.deletingLastPathComponent()
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: directory.path) else {
            return false
        }
        return !wrapperNames.isDisjoint(with: names.map { $0.lowercased() })
    }

    @concurrent public static func install(
        _ plan: Plan, executable: URL, authorizedDirectory: URL, overrides: String?
    ) async throws -> [String: String] {
        let directory = authorizedDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let expected = executable.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard directory.pathComponents == expected.pathComponents else { throw Failure.folderMismatch }
        let executable = directory.appending(path: executable.lastPathComponent, directoryHint: .notDirectory)
        guard try inspect(executable, overrides: overrides) == .install(plan) else { throw Failure.executableChanged }
        let payload = try await download(plan)
        try Task.checkCancellation()

        let lock: SharedSaveFileLock
        do {
            lock = try directoryLock(for: directory, mode: .exclusive)
        } catch SharedSaveError.gamesRunning {
            throw Failure.gameInUse
        }
        defer { lock.close() }
        guard try inspect(executable, overrides: overrides) == .install(plan) else { throw Failure.executableChanged }
        return try publish(payload, in: directory)
    }

    @concurrent public static func removeManagedFiles(
        _ receipts: [String: String],
        executable: URL,
        authorizedDirectory: URL,
        lockDirectory: URL? = nil
    ) async throws {
        guard !receipts.isEmpty else { return }
        let directory = authorizedDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let expected = executable.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard directory.pathComponents == expected.pathComponents else { throw Failure.folderMismatch }
        let lock: SharedSaveFileLock
        do {
            lock = try directoryLock(for: directory, mode: .exclusive, lockDirectory: lockDirectory)
        } catch SharedSaveError.gamesRunning {
            throw Failure.gameInUse
        }
        defer { lock.close() }
        guard receipts.keys.allSatisfy({ wrapperNames.contains($0.lowercased()) }) else {
            throw Failure.managedFilesChanged
        }
        var present: [String] = []
        for (name, receipt) in receipts {
            let parts = receipt.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 3, let expectedDevice = UInt64(parts[0]), let expectedInode = UInt64(parts[1]),
                  parts[2].range(of: "^[0-9a-f]{64}$", options: .regularExpression) != nil else {
                throw Failure.managedFilesChanged
            }
            let url = directory.appending(path: name)
            var info = stat()
            if lstat(url.path, &info) != 0 {
                if errno == ENOENT { continue }
                throw Failure.managedFilesChanged
            }
            guard (info.st_mode & S_IFMT) == S_IFREG,
                  UInt64(info.st_dev) == expectedDevice, UInt64(info.st_ino) == expectedInode,
                  let data = try? Data(contentsOf: url),
                  data.sha256Hex == String(parts[2]) else {
                throw Failure.managedFilesChanged
            }
            present.append(name)
        }
        for name in present {
            let url = directory.appending(path: name)
            guard unlink(url.path) == 0 else { throw currentPOSIXError() }
            var leftover = stat()
            if lstat(url.path, &leftover) == 0 || errno != ENOENT { throw Failure.removalIncomplete }
        }
    }

    static func directoryLock(
        for directory: URL,
        mode: SharedSaveFileLock.Mode,
        lockDirectory: URL? = nil
    ) throws -> SharedSaveFileLock {
        let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let hash = path.sha256Hex
        let baseLockDirectory = lockDirectory
            ?? WhiskyWineInstaller.applicationFolder.appending(path: "Graphics Wrapper Locks")
        let lockURL = baseLockDirectory.appending(path: hash + ".lock")
        return try SharedSaveFileLock(at: lockURL, mode: mode)
    }

    private static func rejectExistingWrapperFiles(in directory: URL) throws {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        guard wrapperNames.isDisjoint(with: names.map { $0.lowercased() }) else { throw Failure.filesConflict }
    }

    private struct Asset {
        let url: URL
        let byteCount: Int
        let sha256: String

        init(_ url: String, byteCount: Int, sha256: String) {
            self.url = URL(string: url)!
            self.byteCount = byteCount
            self.sha256 = sha256
        }
    }

    private static func download(_ plan: Plan) async throws -> [(name: String, data: Data)] {
        let asset: Asset
        let members: [(name: String, path: String)]
        switch plan.wrapper {
        case .cncDDraw:
            asset = Asset("https://github.com/FunkyFr3sh/cnc-ddraw/releases/download/v7.1.0.0/cnc-ddraw.zip",
                          byteCount: 2_688_079, sha256: "0b13ab89a64c9918189b1dadd449ef6ed3cb3b7b19cabd96d8adbd95505bb908")
            members = [("ddraw.ini", "ddraw.ini"), ("ddraw.dll", "ddraw.dll")]
        case .dgVoodoo2:
            throw Failure.invalidDownload
        case .dxWrapper:
            asset = Asset("https://github.com/elishacloud/dxwrapper/releases/download/v1.9.8700.25/dxwrapper.zip",
                          byteCount: 10_835_856, sha256: "e6aa4fc685115c8f73dee4ea2d446b6a1f8b57dd04db9889d2c6d1b6d7b8c825")
            members = [("dxwrapper.dll", "dxwrapper.dll"), ("dxwrapper.ini", "dxwrapper.ini")]
                + plan.modules.map { ($0 + ".dll", "Stub/" + $0 + ".dll") }
        }
        let request = URLRequest(url: asset.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (archive, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https",
              try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == asset.byteCount else {
            throw Failure.invalidDownload
        }
        let hash = try Data(contentsOf: archive).sha256Hex
        guard hash == asset.sha256 else { throw Failure.invalidDownload }
        return try members.map { member in
            try Task.checkCancellation()
            let data = try readMember(member.path, from: archive)
            switch member.name {
            case "ddraw.ini": return (member.name, try cncDDrawConfiguration(data))
            case "dxwrapper.ini": return (member.name, try dxWrapperConfiguration(data, target: plan.target))
            default: return (member.name, data)
            }
        }
    }

    /// 定制 cnc-ddraw 默认配置：启用无边框全屏窗口（fullscreen=true + windowed=true）并保持原始宽高比（maintas=true）
    static func cncDDrawConfiguration(_ data: Data) throws -> Data {
        guard let text = String(data: data, encoding: .utf8) else { throw Failure.invalidDownload }
        let lineEnding = text.contains("\r\n") ? "\r\n" : "\n"
        var lines = text.components(separatedBy: lineEnding)
        var inDDrawSection = false
        var updatedKeys: Set<String> = []
        let targetKeys: Set<String> = ["fullscreen", "windowed", "maintas"]

        for index in lines.indices {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            if trimmed.hasPrefix("[") {
                inDDrawSection = trimmed.caseInsensitiveCompare("[ddraw]") == .orderedSame
                continue
            }
            guard inDDrawSection, !trimmed.isEmpty, !trimmed.hasPrefix(";"), !trimmed.hasPrefix("#"),
                  let eqIndex = trimmed.firstIndex(of: "=") else { continue }
            let rawKey = trimmed[..<eqIndex].trimmingCharacters(in: .whitespaces)
            let lowerKey = rawKey.lowercased()
            guard targetKeys.contains(lowerKey) else { continue }
            lines[index] = "\(rawKey)=true"
            updatedKeys.insert(lowerKey)
        }

        guard updatedKeys == targetKeys else { throw Failure.invalidDownload }
        return Data(lines.joined(separator: lineEnding).utf8)
    }

    static func dxWrapperConfiguration(_ data: Data, target: Plan.Target) throws -> Data {
        guard var configuration = String(data: data, encoding: .utf8) else { throw Failure.invalidDownload }
        let d3d8 = target == .direct3D8 || target == .direct3D8And9
        let d3d9 = target == .direct3D9 || target == .direct3D8And9
        guard configuration.contains("D3d8to9                    = 0"),
              configuration.contains("EnableD3d9Wrapper          = 0") else { throw Failure.invalidDownload }
        configuration = configuration.replacingOccurrences(
            of: "D3d8to9                    = 0", with: "D3d8to9                    = \(d3d8 ? 1 : 0)"
        ).replacingOccurrences(
            of: "EnableD3d9Wrapper          = 0", with: "EnableD3d9Wrapper          = \(d3d9 ? 1 : 0)"
        )

        // 为老 Direct3D 8/9 游戏默认启用无边框全屏窗口模式（FullscreenWindowMode = 1）
        let lineEnding = configuration.contains("\r\n") ? "\r\n" : "\n"
        var lines = configuration.components(separatedBy: lineEnding)
        var updatedFullscreenWindowMode = false

        for index in lines.indices {
            let trimmed = lines[index].trimmingCharacters(in: .whitespaces)
            let uncommented = trimmed.hasPrefix(";")
                ? String(trimmed.dropFirst()).trimmingCharacters(in: .whitespaces)
                : trimmed
            guard let eqIndex = uncommented.firstIndex(of: "="),
                  uncommented[..<eqIndex].trimmingCharacters(in: .whitespaces)
                    .caseInsensitiveCompare("FullscreenWindowMode") == .orderedSame else { continue }
            let valueAndComment = uncommented[uncommented.index(after: eqIndex)...]
            let commentSuffix = valueAndComment.firstIndex(of: ";")
                .map { " " + String(valueAndComment[$0...]) } ?? ""
            lines[index] = "FullscreenWindowMode       = 1\(commentSuffix)"
            updatedFullscreenWindowMode = true
            break
        }

        if !updatedFullscreenWindowMode {
            if let sectionIndex = lines.firstIndex(where: {
                $0.trimmingCharacters(in: .whitespaces).caseInsensitiveCompare("[d3d9]") == .orderedSame
            }) {
                lines.insert("FullscreenWindowMode       = 1", at: sectionIndex + 1)
            } else {
                lines.append(contentsOf: ["", "[d3d9]", "FullscreenWindowMode       = 1"])
            }
        }

        return Data(lines.joined(separator: lineEnding).utf8)
    }

    private static func readMember(_ member: String, from archive: URL) throws -> Data {
        // Stream only predefined members of the digest-verified archive. Never unpack arbitrary paths.
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(filePath: "/usr/bin/unzip")
        process.arguments = ["-p", archive.path, member]
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        let data = try output.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        guard process.terminationStatus == 0, !data.isEmpty else { throw Failure.invalidDownload }
        return data
    }

    @discardableResult
    static func publish(_ files: [(name: String, data: Data)], in directory: URL) throws -> [String: String] {
        guard !files.isEmpty, files.allSatisfy({ wrapperNames.contains($0.name.lowercased()) }) else {
            throw Failure.invalidDownload
        }
        let fm = FileManager.default
        try rejectExistingWrapperFiles(in: directory)
        let staging = fm.uniqueTempURL(beside: directory.appending(path: ".galvados-wrapper"))
        try fm.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { _ = rmdir(staging.path) }
        defer {
            for file in files { try? fm.removeItem(at: staging.appending(path: file.name)) }
        }

        for file in files {
            try file.data.write(to: staging.appending(path: file.name), options: .withoutOverwriting)
        }
        try rejectExistingWrapperFiles(in: directory)
        var published: [(destination: URL, device: dev_t, inode: ino_t)] = []
        do {
            for file in files {
                let staged = staging.appending(path: file.name)
                let destination = directory.appending(path: file.name)
                var info = stat()
                guard lstat(staged.path, &info) == 0 else { throw currentPOSIXError() }
                guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                    if errno == EEXIST { throw Failure.filesConflict }
                    throw currentPOSIXError()
                }
                published.append((destination, info.st_dev, info.st_ino))
            }
        } catch {
            for file in published.reversed() {
                var info = stat()
                if lstat(file.destination.path, &info) == 0, info.st_dev == file.device, info.st_ino == file.inode {
                    if unlink(file.destination.path) != 0 {
                        Logger.wineKit.error("Could not roll back a newly added graphics wrapper file: \(errno)")
                    }
                }
            }
            throw error
        }
        return try Dictionary(uniqueKeysWithValues: files.map { file in
            let url = directory.appending(path: file.name)
            var info = stat()
            guard lstat(url.path, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
                  let data = try? Data(contentsOf: url) else { throw Failure.managedFilesChanged }
            let digest = data.sha256Hex
            return (file.name, "\(info.st_dev):\(info.st_ino):\(digest)")
        })
    }

    private static func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
