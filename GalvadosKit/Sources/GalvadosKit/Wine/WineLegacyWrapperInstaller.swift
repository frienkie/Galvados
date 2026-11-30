import CryptoKit
import Darwin
import Foundation
import os

/// Installs only upstream graphics wrappers identified from the selected executable's static imports.
public enum WineLegacyWrapperInstaller {
    public struct Plan: Equatable, Sendable {
        public enum Target: Equatable, Sendable {
            case directDraw, gdi, direct3D8, direct3D8And9, direct3D9
        }

        public let target: Target

        public var wrapper: WineLegacyGraphicsCompatibility.Wrapper {
            switch target {
            case .directDraw, .gdi: .cncDDraw
            case .direct3D8, .direct3D8And9, .direct3D9: .dxWrapper
            }
        }

        fileprivate var module: String {
            switch target {
            case .directDraw, .gdi: "ddraw"
            case .direct3D8, .direct3D8And9: "d3d8"
            case .direct3D9: "d3d9"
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

    static func recommendation(machine: UInt16, imports: Set<String>, hasGDIDrawing: Bool = false) -> Plan? {
        // Both pinned archives ship only x86 DLLs for these graphics APIs.
        guard machine == 0x014c, !imports.contains("d3dimm.dll") else { return nil }
        let directDraw = imports.contains("ddraw.dll")
        let d3d8 = imports.contains("d3d8.dll")
        let d3d9 = imports.contains("d3d9.dll")
        guard !(directDraw && (d3d8 || d3d9)) else { return nil }
        if directDraw { return Plan(target: .directDraw) }
        if d3d8 { return Plan(target: d3d9 ? .direct3D8And9 : .direct3D8) }
        if d3d9 { return Plan(target: .direct3D9) }

        // GDI is also used by launchers and modern engines. Require a drawing import; do not
        // infer a GDI renderer when the executable also imports a newer graphics API.
        if hasGDIDrawing, imports.contains("gdi32.dll"), imports.isDisjoint(with: newerGraphics) {
            return Plan(target: .gdi)
        }
        return nil
    }

    private static func inspect(_ executable: URL, overrides: String?) throws -> Scan {
        let values = try executable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
        guard executable.pathExtension.lowercased() == "exe",
              values.isRegularFile == true, values.isSymbolicLink != true else { return .noMatch }
        let existing = try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable)
        if !existing.isEmpty { return .installed }
        guard let pe = try? PEFile(url: executable), pe.architecture == .x32, pe.coffFileHeader.machine == 0x014c,
              let imports = try? pe.staticImports() else { return .noMatch }
        let directory = executable.deletingLastPathComponent()
        let plan: Plan?
        if imports.dllNames.contains("ddraw.dll") {
            plan = recommendation(machine: pe.coffFileHeader.machine, imports: imports.dllNames)
        } else if imports.dllNames.contains("d3d8.dll") || imports.dllNames.contains("d3d9.dll") {
            guard imports.dllNames.isDisjoint(with: newerGraphics) else { return .noMatch }
            plan = recommendation(machine: pe.coffFileHeader.machine, imports: imports.dllNames)
        } else if !imports.dllNames.isDisjoint(with: legacyGraphics) {
            return .noMatch
        } else if imports.dllNames.isDisjoint(with: newerGraphics), try detectsGDIDrawing(imports, in: directory) {
            plan = Plan(target: .gdi)
        } else {
            plan = nil
        }
        guard let plan else { return .noMatch }
        try rejectExistingWrapperFiles(in: directory)
        guard WineWinMMBridge.allowsNativeFirst(plan.module, in: overrides),
              plan.target != .direct3D8And9 || WineWinMMBridge.allowsNativeFirst("d3d9", in: overrides) else {
            throw Failure.incompatibleOverrides
        }
        return .install(plan)
    }

    private static func detectsGDIDrawing(_ imports: PEFile.StaticImports, in directory: URL) throws -> Bool {
        // Some engines (e.g. ISM) draw from a local engine DLL instead of the executable.
        // Inspect only directly imported DLLs alongside the executable, never recurse or search other paths.
        let entries = try FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey], options: [.skipsHiddenFiles]
        )
        let localDLLs = entries.filter { entry in
            let name = entry.lastPathComponent.lowercased()
            return name.hasSuffix(".dll") && !name.contains("\\") && !name.contains(":") && imports.dllNames.contains(name)
        }
        var drawing = imports.hasGDIDrawing
        for entry in localDLLs {
            let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { continue }
            guard let pe = try? PEFile(url: entry), pe.architecture == .x32, pe.coffFileHeader.machine == 0x014c,
                  let dependency = try? pe.staticImports() else { continue }
            if !dependency.dllNames.isDisjoint(with: legacyGraphics) || !dependency.dllNames.isDisjoint(with: newerGraphics) {
                return false
            }
            drawing = drawing || dependency.hasGDIDrawing
        }
        return drawing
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
        _ receipts: [String: String], executable: URL, authorizedDirectory: URL
    ) async throws {
        guard !receipts.isEmpty else { return }
        let directory = authorizedDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let expected = executable.deletingLastPathComponent().standardizedFileURL.resolvingSymlinksInPath()
        guard directory.pathComponents == expected.pathComponents else { throw Failure.folderMismatch }
        let lock: SharedSaveFileLock
        do {
            lock = try directoryLock(for: directory, mode: .exclusive)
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
                  SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == String(parts[2]) else {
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

    static func directoryLock(for directory: URL, mode: SharedSaveFileLock.Mode) throws -> SharedSaveFileLock {
        let path = directory.standardizedFileURL.resolvingSymlinksInPath().path
        let hash = SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined()
        let lockURL = WhiskyWineInstaller.applicationFolder.appending(path: "Graphics Wrapper Locks")
            .appending(path: hash + ".lock")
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
            members = [("dxwrapper.dll", "dxwrapper.dll"), ("dxwrapper.ini", "dxwrapper.ini"),
                       (plan.module + ".dll", "Stub/" + plan.module + ".dll")]
        }
        let request = URLRequest(url: asset.url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        let (archive, response) = try await URLSession.shared.download(for: request)
        defer { try? FileManager.default.removeItem(at: archive) }
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url?.scheme == "https",
              try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize == asset.byteCount else {
            throw Failure.invalidDownload
        }
        let hash = SHA256.hash(data: try Data(contentsOf: archive)).map { String(format: "%02x", $0) }.joined()
        guard hash == asset.sha256 else { throw Failure.invalidDownload }
        return try members.map { member in
            try Task.checkCancellation()
            let data = try readMember(member.path, from: archive)
            guard member.name == "dxwrapper.ini" else { return (member.name, data) }
            return (member.name, try dxWrapperConfiguration(data, target: plan.target))
        }
    }

    private static func dxWrapperConfiguration(_ data: Data, target: Plan.Target) throws -> Data {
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
        return Data(configuration.utf8)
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
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            return (file.name, "\(info.st_dev):\(info.st_ino):\(digest)")
        })
    }

    private static func currentPOSIXError() -> POSIXError {
        POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}
