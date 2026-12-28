//
//  Wine.swift
//  Whisky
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
import Darwin
import os

// swiftlint:disable file_length type_body_length

/// Holds a latency-critical macOS activity assertion while Windows programs run.
private final class WineAudioActivityTracker: Sendable {
    static let shared = WineAudioActivityTracker()

    private struct State: @unchecked Sendable {
        var token: NSObjectProtocol?
        var generation: UInt64 = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    func beginProgramSession() {
        let gen = state.withLock { current -> UInt64 in
            if current.token == nil {
                current.token = ProcessInfo.processInfo.beginActivity(
                    options: [.userInitiated, .latencyCritical],
                    reason: "Running Windows program and CoreAudio stream in Wine"
                )
            }
            current.generation &+= 1
            return current.generation
        }

        // Release automatically after 2 hours if no newer launch occurred and killBottle wasn't called.
        Task.detached(priority: .utility) {
            try? await Task.sleep(for: .seconds(7200))
            Self.shared.endIfUnchanged(generation: gen)
        }
    }

    func endAll() {
        state.withLock { current in
            if let token = current.token {
                ProcessInfo.processInfo.endActivity(token)
                current.token = nil
            }
            current.generation &+= 1
        }
    }

    private func endIfUnchanged(generation: UInt64) {
        state.withLock { current in
            guard current.generation == generation, let token = current.token else { return }
            ProcessInfo.processInfo.endActivity(token)
            current.token = nil
        }
    }
}

public enum WineLaunchError: LocalizedError, Sendable {
    case syncBootstrapFailed(String)
    case conflictingActiveBackend(activeBackend: GraphicsBackend, requestedBackend: GraphicsBackend)
    case localeDetectionFailed
    case processFailed(status: Int32, details: String)

    public var alertTitle: String? {
        switch self {
        case .syncBootstrapFailed:
            return nil
        case .localeDetectionFailed:
            return String(localized: "program.localeDetectionFailed.title", defaultValue: "Cannot Detect Game Locale")
        case .processFailed:
            return String(localized: "program.launchFailed.title", defaultValue: "Game Launch Failed")
        case .conflictingActiveBackend:
            return String(
                localized: "alert.backendConflict.title",
                defaultValue: "Cannot Run Different Graphics Backends"
            )
        }
    }

    public var errorDescription: String? {
        switch self {
        case let .syncBootstrapFailed(detail):
            return detail.isEmpty ? "Wine synchronization initialization failed." : detail
        case .localeDetectionFailed:
            return String(
                localized: "program.localeDetectionFailed.message",
                defaultValue: "The game locale could not be selected automatically. Please choose it manually in the program settings."
            )
        case let .processFailed(status, details):
            let template = String(
                localized: "program.launchFailed.message",
                defaultValue: "Wine exited with status %1$@.\n%2$@"
            )
            return String(format: template, String(status), details)
        case let .conflictingActiveBackend(activeBackend, requestedBackend):
            let template = String(
                localized: "alert.backendConflict.message",
                defaultValue: "Running games with different graphics backends (%1$@ and %2$@) in the same bottle is not supported. Please create a new bottle."
            )
            return String(format: template, activeBackend.pretty(), requestedBackend.pretty())
        }
    }
}

public class Wine {
    private struct LaunchTimings {
        private let start = ContinuousClock.now
        private var last = ContinuousClock.now
        private var samples: [String] = []

        mutating func mark(_ phase: String) {
            let now = ContinuousClock.now
            samples.append("\(phase)=\(Self.milliseconds(last.duration(to: now)))")
            last = now
        }

        func summary(backend: GraphicsBackend, enhancedCompatibility: Bool) -> String {
            let total = Self.milliseconds(start.duration(to: last))
            return samples.joined(separator: ", ")
                + ", total=\(total), backend=\(backend.rawValue), enhancedCompatibility=\(enhancedCompatibility)"
        }

        static func milliseconds(_ duration: Duration) -> Int64 {
            let (seconds, attoseconds) = duration.components
            return seconds * 1_000 + attoseconds / 1_000_000_000_000_000
        }
    }

    private struct PreparedBackendKey: Equatable, Sendable {
        let backend: GraphicsBackend
        let metalFX: Bool
    }

    private struct GraphicImportsCacheKey: Hashable, Sendable {
        let path: String
        let inode: UInt64
        let size: Int64
        let mtimeSec: Int
        let mtimeNsec: Int
    }

    private struct RegistryOverlayKey: Hashable, Sendable {
        let bottlePath: String
        let key: String
        let name: String
    }

    private enum RegistryOverlayEntry: Sendable {
        case value(String)
        case deleted
    }

    // 常驻 wineserver 空闲 5 分钟后自动退出，兼顾热启动速度与闲置内存释放
    static let persistentServerIdleTimeoutSeconds: Int = 300
    // -p 与秒数必须紧连传递，不能拆分为两个参数
    static let persistentServerArgument: String = "-p\(persistentServerIdleTimeoutSeconds)"
    private static let persistentServerRefreshMarginSeconds: Int = 15

    private struct SessionState: Sendable {
        var prewarmingPaths: Set<String> = []
        var prewarmedSyncModes: [String: EnhancedSync] = [:]
        var serverLastActivity: [String: ContinuousClock.Instant] = [:]
        var serverGenerations: [String: UInt64] = [:]
        var activeProgramCounts: [String: Int] = [:]
        var activeBackends: [String: GraphicsBackend] = [:]
        var activeRootPIDs: [String: pid_t] = [:]
        var activeSessionRetinaModes: [String: Bool] = [:]
        var dirtyRetinaBottles: Set<String> = []
        var preparedBackends: [String: PreparedBackendKey] = [:]
        var steeredDXVKTargets: Set<String> = []
        var registryOverlay: [RegistryOverlayKey: RegistryOverlayEntry] = [:]
    }

    static func isPersistentServerAssumedAlive(
        hasRecordedMode: Bool,
        activeProgramCount: Int,
        lastActivity: ContinuousClock.Instant?,
        now: ContinuousClock.Instant = .now,
        idleTimeout: Duration = .seconds(persistentServerIdleTimeoutSeconds)
    ) -> Bool {
        guard hasRecordedMode else { return false }
        if activeProgramCount > 0 { return true }
        guard let lastActivity else { return false }
        return lastActivity.duration(to: now) < idleTimeout
    }

    private static let sessionState = OSAllocatedUnfairLock(initialState: SessionState())
    private static let graphicImportsCache = OSAllocatedUnfairLock(
        initialState: [GraphicImportsCacheKey: Set<String>]()
    )
    // 串行化 wineserver 重置与常驻启动，避免并发启动竞态杀死或重复拉起守护进程
    private static let serverLifecycleLock = NSRecursiveLock()

    private static func bottleKey(for bottleURL: URL) -> String {
        bottleURL.standardizedFileURL.path(percentEncoded: false)
    }

    /// URL to the installed `DXVK` folder
    private static let dxvkFolder: URL = WhiskyWineInstaller.libraryFolder.appending(path: "DXVK")
    /// URL to the installed `DXMT` Direct3D-11-to-Metal folder
    private static let dxmtFolder: URL = WhiskyWineInstaller.libraryFolder.appending(path: "DXMT")
    /// URL to the installed Wine `lib/wine` builtin DLL directory
    private static let wineLibFolder: URL = WhiskyWineInstaller.libraryFolder
        .appending(path: "Wine").appending(path: "lib").appending(path: "wine")
    /// Wine's 16-byte DOS stub signature for builtin placeholder DLLs at offset 0x40
    static let builtinMarker = Data("Wine builtin DLL".utf8)
    static let strippedDosStubBytes = Data([
        0x0E, 0x1F, 0xBA, 0x0E, 0x00, 0xB4, 0x09, 0xCD,
        0x21, 0xB8, 0x01, 0x4C, 0xCD, 0x21, 0x90, 0x90
    ])
    /// Path to the `wine64` binary
    public static let wineBinary: URL = WhiskyWineInstaller.binFolder.appending(path: "wine64")
    /// Parth to the `wineserver` binary
    private static let wineserverBinary: URL = WhiskyWineInstaller.binFolder.appending(path: "wineserver")

    /// Run a process on a executable file given by the `executableURL`
    private static func runProcess(
        name: String? = nil, args: [String], environment: [String: String], executableURL: URL, directory: URL? = nil,
        fileHandle: FileHandle?, interactive: Bool = false, wrapperLease: SharedSaveFileLock? = nil
    ) throws -> AsyncStream<ProcessOutput> {
        let process = Process()
        process.executableURL = executableURL
        process.arguments = args
        process.currentDirectoryURL = directory ?? executableURL.deletingLastPathComponent()
        process.environment = environment
        process.qualityOfService = interactive ? .userInteractive : .userInitiated

        return try process.runStream(
            name: name ?? args.joined(separator: " "), fileHandle: fileHandle, wrapperLease: wrapperLease
        )
    }

    /// Run a `wine` process with the given arguments and environment variables returning a stream of output
    private static func runWineProcess(
        name: String? = nil, args: [String], environment: [String: String] = [:],
        directory: URL? = nil, fileHandle: FileHandle?, interactive: Bool = false, wrapperLease: SharedSaveFileLock? = nil
    ) throws -> AsyncStream<ProcessOutput> {
        return try runProcess(
            name: name, args: args, environment: environment, executableURL: wineBinary,
            directory: directory, fileHandle: fileHandle, interactive: interactive, wrapperLease: wrapperLease
        )
    }

    /// Run a `wineserver` process with the given arguments and environment variables returning a stream of output
    private static func runWineserverProcess(
        name: String? = nil, args: [String], environment: [String: String] = [:],
        fileHandle: FileHandle?
    ) throws -> AsyncStream<ProcessOutput> {
        return try runProcess(
            name: name, args: args, environment: environment, executableURL: wineserverBinary,
            fileHandle: fileHandle
        )
    }

    private static func runPreparedWineProcess(
        name: String?, args: [String], bottle: Bottle, environment: [String: String],
        directory: URL?, interactive: Bool, launchTimings: String? = nil, wrapperLease: SharedSaveFileLock? = nil
    ) throws -> AsyncStream<ProcessOutput> {
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        fileHandle.writeInfo(for: bottle)
        if let launchTimings { fileHandle.write(line: "Launch preparation (ms): \(launchTimings)\n\n") }
        return try runWineProcess(
            name: name, args: args, environment: environment,
            directory: directory, fileHandle: fileHandle, interactive: interactive, wrapperLease: wrapperLease
        )
    }

    /// Run a `wineserver` process with the given arguments and environment variables returning a stream of output
    public static func runWineserverProcess(
        name: String? = nil, args: [String], bottle: Bottle, environment: [String: String] = [:]
    ) throws -> AsyncStream<ProcessOutput> {
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        fileHandle.writeInfo(for: bottle)

        return try runWineserverProcess(
            name: name, args: args,
            environment: constructWineServerEnvironment(for: bottle, environment: environment),
            fileHandle: fileHandle
        )
    }

    /// Execute a Windows program directly via `wine64` (or `wine start /unix` for non-`.exe` files)
    public static func runProgram(
        at url: URL, args: [String] = [], bottle: Bottle, environment: [String: String] = [:]
    ) async throws {
        var timings = LaunchTimings()
        Logger.wineKit.info("Program launch requested: \(url.path(percentEncoded: false), privacy: .private)")
        if url.pathExtension.lowercased() == "exe",
           bottle.settings.locale == .auto,
           environment["LC_ALL"] == nil,
           environment["LANG"] == nil,
           WineBottleProvisioning.detectExecutableLocale(for: url) == nil {
            Logger.wineKit.warning("Program launch blocked because locale detection failed")
            throw WineLaunchError.localeDetectionFailed
        }
        // 单次读取每游戏兼容性配置并同时复用于后端选择、显示模拟与增强兼容模式
        let compatibility = ProgramCompatibilitySettings.load(for: url, in: bottle.url)
        // 先行解析并锁定活跃后端；若同容器正在运行不同后端的游戏，立即阻止启动且不触碰容器 DLL
        let resolvedBackend = resolveGraphicsBackend(
            for: bottle,
            executableURL: url,
            preferredSelection: compatibility.graphicsBackend ?? .auto
        )
        try acquireActiveProgramSession(for: bottle.url, backend: resolvedBackend)
        defer { endActiveProgram(for: bottle.url) }
        WineAudioActivityTracker.shared.beginProgramSession()

        let useEnhancedCompatibility = compatibility.isEnabled
        await WineBottleProvisioning.ensureBottleProvisioned(bottle: bottle)
        timings.mark("provisioning")
        let steeredToDXVK = try prepareGraphicsBackendReturningSteered(
            for: bottle,
            executableURL: url,
            preResolvedBackend: resolvedBackend
        )
        if steeredToDXVK {
            try? await writeSteeredDXVKAppDefaults(for: url, bottle: bottle)
        }
        timings.mark("graphics")

        let effectiveRetinaMode = await reconcileRetinaModeBeforeLaunch(for: bottle, environment: environment)
        ensurePersistentServer(for: bottle)
        timings.mark("wineserver")
        let sharedSaves = beginSharedSaveSession(for: bottle, environment: environment)
        defer { sharedSaves?.finish() }
        timings.mark("sharedSaves")
        if (environment["WINEPREFIX"] ?? bottle.url.path) == bottle.url.path {
            await applyDisplayModeset(for: url, bottle: bottle, enabled: compatibility.emulateModeset == true)
        }
        timings.mark("displayCompatibility")
        let wrapperLease = try wrapperLaunchLease(for: url)
        let launchEnvironment = prepareProgramEnvironment(
            for: bottle,
            executableURL: url,
            environment: environment,
            enhancedCompatibilityMode: useEnhancedCompatibility,
            preResolvedBackend: resolvedBackend
        )
        timings.mark("environmentAndWinMM")

        let launchArgs: [String]
        if url.pathExtension.lowercased() == "exe" {
            launchArgs = [url.path(percentEncoded: false)] + args
        } else {
            launchArgs = ["start", "/wait", "/unix", url.path(percentEncoded: false)] + args
        }

        let launchTimings = timings.summary(backend: resolvedBackend, enhancedCompatibility: useEnhancedCompatibility)
        @Sendable func executeOnce(attempt: Int) async throws -> (status: Int32, syncFailed: Bool, syncDetail: String, errorDetails: String) {
            var syncFailed = false
            var syncDetail = ""
            var status: Int32 = 0
            var errorLines: [String] = []

            for await output in try Self.runPreparedWineProcess(
                name: url.lastPathComponent, args: launchArgs, bottle: bottle, environment: launchEnvironment,
                directory: url.deletingLastPathComponent(), interactive: true,
                launchTimings: "\(launchTimings), attempt=\(attempt)", wrapperLease: wrapperLease
            ) {
                switch output {
                case let .error(line), let .message(line):
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if Self.isHighValueLaunchError(trimmed), !errorLines.contains(trimmed) {
                        errorLines.append(trimmed)
                    }
                    if line.contains("msync_init")
                        || line.contains("Failed bootstrap_look_up")
                        || line.contains("err:sync:") {
                        syncFailed = true
                        if syncDetail.isEmpty {
                            syncDetail = line.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                case let .terminated(process):
                    status = process.terminationStatus
                case let .started(process):
                    let pid = process.processIdentifier
                    WineAudioForwarder.shared.start(processID: pid)
                    let key = Self.bottleKey(for: bottle.url)
                    Self.sessionState.withLock { state in
                        state.activeRootPIDs[key] = pid
                        state.activeSessionRetinaModes[key] = effectiveRetinaMode
                    }
                    if let algorithm = bottle.settings.upscalingAlgorithm, !effectiveRetinaMode {
                        WineWindowUpscaler.shared.startSession(
                            bottleURL: bottle.url,
                            rootPID: pid,
                            algorithm: algorithm,
                            hudEnabled: bottle.settings.upscalingHud
                        )
                    }
                }
            }
            return (status, syncFailed, syncDetail, errorLines.prefix(4).joined(separator: "\n"))
        }

        var outcome = try await executeOnce(attempt: 1)
        if outcome.syncFailed && outcome.status != 0 {
            let retryStart = ContinuousClock.now
            forceResetServerSynchronously(for: bottle)
            ensurePersistentServer(for: bottle, markReady: true)
            let elapsed = LaunchTimings.milliseconds(retryStart.duration(to: .now))
            Logger.wineKit.notice("Wine synchronization retry prepared in \(elapsed) ms")
            outcome = try await executeOnce(attempt: 2)
        }
        if outcome.syncFailed && outcome.status != 0 {
            throw WineLaunchError.syncBootstrapFailed(outcome.syncDetail)
        }
        if outcome.status != 0 {
            let details = outcome.errorDetails.isEmpty
                ? "No diagnostic output was reported by Wine."
                : outcome.errorDetails
            throw WineLaunchError.processFailed(status: outcome.status, details: details)
        }
    }

    private static func isHighValueLaunchError(_ line: String) -> Bool {
        guard !line.isEmpty else { return false }
        let lowercased = line.lowercased()
        return lowercased.contains(":err:")
            || lowercased.contains("wine: error")
            || lowercased.contains("failed to")
            || lowercased.contains("failed ")
            || lowercased.contains("could not")
            || lowercased.contains("unable to")
            || lowercased.contains("aborting")
            || lowercased.contains("initializing dlls")
            || lowercased.contains("exception")
    }

    /// Restarts an idle bottle's `wineserver` when the user changes its sync mode.
    public static func handleEnhancedSyncChange(for bottle: Bottle) {
        let key = bottleKey(for: bottle.url)
        let hasActive = sessionState.withLock { ($0.activeProgramCounts[key] ?? 0) > 0 }
        guard !hasActive else { return }
        Task.detached(priority: .utility) {
            await restartServer(bottle: bottle)
            prewarmBottle(bottle)
        }
    }

    /// 判断运行中的游戏会话是否允许热启动或热切换超分辨率覆层
    /// 原生 Retina 2x 会话已按物理像素渲染，禁止再叠加 1x→2x 超分覆层
    static func shouldAllowLiveUpscalingStart(forActiveSessionRetinaMode activeRetina: Bool?) -> Bool {
        activeRetina != true
    }

    /// 通知正在运行的游戏容器热切换或启停实时超分辨率覆层
    public static func handleUpscalingAlgorithmChange(for bottle: Bottle) {
        let key = bottleKey(for: bottle.url)
        let (activePID, activeRetina) = sessionState.withLock { state -> (pid_t?, Bool?) in
            guard (state.activeProgramCounts[key] ?? 0) > 0 else { return (nil, nil) }
            return (state.activeRootPIDs[key], state.activeSessionRetinaModes[key])
        }
        guard let algorithm = bottle.settings.upscalingAlgorithm else {
            WineWindowUpscaler.shared.stopSession(for: bottle.url)
            return
        }
        guard shouldAllowLiveUpscalingStart(forActiveSessionRetinaMode: activeRetina) else {
            Logger.wineKit.notice("Upscaling deferred until game restart because the active session is running in native Retina mode")
            WineWindowUpscaler.shared.stopSession(for: bottle.url)
            return
        }
        WineWindowUpscaler.shared.updateAlgorithm(
            for: bottle.url,
            algorithm: algorithm,
            activeRootPID: activePID,
            hudEnabled: bottle.settings.upscalingHud
        )
    }

    /// 实时切换当前游戏容器左上角超分辨率 HUD 的显示状态
    public static func handleUpscalingHudChange(for bottle: Bottle) {
        WineWindowUpscaler.shared.setHudEnabled(
            for: bottle.url,
            enabled: bottle.settings.upscalingHud
        )
    }

    /// 在拉起常驻 wineserver 与游戏进程前同步 RetinaMode 并按需重置旧 wineserver
    private static func reconcileRetinaModeBeforeLaunch(
        for bottle: Bottle,
        environment: [String: String]
    ) async -> Bool {
        guard (environment["WINEPREFIX"] ?? bottle.url.path) == bottle.url.path else {
            return false
        }
        let key = bottleKey(for: bottle.url)
        let currentRetina = (try? await Wine.retinaMode(bottle: bottle)) ?? false
        var effectiveRetina = currentRetina
        if bottle.settings.upscalingAlgorithm != nil {
            if currentRetina {
                do {
                    try await Wine.addRegistryKey(
                        bottle: bottle,
                        key: RegistryKey.macDriver.rawValue,
                        name: "RetinaMode",
                        data: "n",
                        type: .string
                    )
                    _ = sessionState.withLock { $0.dirtyRetinaBottles.insert(key) }
                } catch {
                    Logger.wineKit.error("Failed to disable RetinaMode before upscaled launch: \(error.localizedDescription)")
                }
            }
            effectiveRetina = false
        }
        let needsServerReset = sessionState.withLock { $0.dirtyRetinaBottles.contains(key) }
        if needsServerReset {
            Logger.wineKit.info("Resetting persistent wineserver to apply updated RetinaMode")
            forceResetServerSynchronously(for: bottle)
        }
        return effectiveRetina
    }

    /// Pre-warms `wineserver -p<timeout>` and core Wine background services for a bottle
    /// without blocking the caller or emitting launch logs.
    public static func prewarmBottle(_ bottle: Bottle) {
        guard WhiskyWineInstaller.isWhiskyWineInstalled(),
              bottle.isAvailable,
              !bottle.inFlight else {
            return
        }
        let key = bottleKey(for: bottle.url)
        let desiredMode = bottle.settings.enhancedSync
        let startGeneration = sessionState.withLock { state -> UInt64? in
            let stillAlive = isPersistentServerAssumedAlive(
                hasRecordedMode: state.prewarmedSyncModes[key] == desiredMode,
                activeProgramCount: state.activeProgramCounts[key] ?? 0,
                lastActivity: state.serverLastActivity[key],
                idleTimeout: .seconds(persistentServerIdleTimeoutSeconds - persistentServerRefreshMarginSeconds)
            )
            guard !state.prewarmingPaths.contains(key), !stillAlive else {
                return nil
            }
            state.prewarmingPaths.insert(key)
            return state.serverGenerations[key, default: 0]
        }
        guard let startGeneration else { return }

        Task.detached(priority: .utility) {
            await WineBottleProvisioning.ensureBottleProvisioned(bottle: bottle)
            // 仅在容器内无活跃程序时准备默认后端，避免预热覆盖正在运行游戏的图形 DLL
            if sessionState.withLock({ ($0.activeProgramCounts[key] ?? 0) == 0 }) {
                try? prepareGraphicsBackend(for: bottle)
            }
            ensurePersistentServer(for: bottle, markReady: false)

            @Sendable func runProbe() -> Int32 {
                let process = Process()
                process.executableURL = wineBinary
                process.arguments = ["cmd", "/c", "exit"]
                process.currentDirectoryURL = wineBinary.deletingLastPathComponent()
                process.environment = constructWineEnvironment(for: bottle)
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                process.qualityOfService = .utility

                do {
                    try process.run()
                    process.waitUntilExit()
                    return process.terminationStatus
                } catch {
                    Logger.wineKit.debug("Bottle prewarm probe failed: \(error.localizedDescription)")
                    return -1
                }
            }

            var status = runProbe()
            if status != 0 {
                forceResetServerSynchronously(for: bottle)
                ensurePersistentServer(for: bottle, markReady: false)
                status = runProbe()
            }

            let didComplete = (status == 0)
            sessionState.withLock { state in
                state.prewarmingPaths.remove(key)
                // 若预热期间触发了重启或 killBottle，丢弃过期预热结果避免覆盖新代数状态
                guard state.serverGenerations[key, default: 0] == startGeneration else { return }
                if didComplete {
                    state.prewarmedSyncModes[key] = desiredMode
                    state.serverLastActivity[key] = .now
                } else {
                    state.prewarmedSyncModes.removeValue(forKey: key)
                    state.serverLastActivity.removeValue(forKey: key)
                }
            }
        }
    }

    private static func runWineserverKillsConcurrently(
        environments: [[String: String]],
        timeout: TimeInterval = 0.8
    ) {
        guard !environments.isEmpty,
              FileManager.default.isExecutableFile(atPath: wineserverBinary.path(percentEncoded: false)) else {
            return
        }
        var processes: [Process] = []
        processes.reserveCapacity(environments.count)
        for env in environments {
            let process = Process()
            process.executableURL = wineserverBinary
            process.arguments = ["-k"]
            process.environment = env
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            do {
                try process.run()
                processes.append(process)
            } catch {
                Logger.wineKit.debug("Failed to launch wineserver -k: \(error.localizedDescription)")
            }
        }
        guard !processes.isEmpty else { return }
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !processes.contains(where: \.isRunning) {
                return
            }
            Thread.sleep(forTimeInterval: 0.015)
        }
        for process in processes where process.isRunning {
            process.terminate()
        }
    }

    private static func forceResetServerSynchronously(for bottle: Bottle) {
        serverLifecycleLock.lock()
        defer { serverLifecycleLock.unlock() }
        let key = bottleKey(for: bottle.url)
        sessionState.withLock { state in
            state.prewarmedSyncModes.removeValue(forKey: key)
            state.serverLastActivity.removeValue(forKey: key)
            state.preparedBackends.removeValue(forKey: key)
            state.dirtyRetinaBottles.remove(key)
            state.serverGenerations[key, default: 0] &+= 1
        }
        guard FileManager.default.isExecutableFile(atPath: wineserverBinary.path(percentEncoded: false)) else {
            return
        }
        let serverEnv = constructWineServerEnvironment(for: bottle)

        let killProc = Process()
        killProc.executableURL = wineserverBinary
        killProc.arguments = ["-k"]
        killProc.environment = serverEnv
        killProc.standardOutput = FileHandle.nullDevice
        killProc.standardError = FileHandle.nullDevice
        try? killProc.run()
        killProc.waitUntilExit()

        let waitProc = Process()
        waitProc.executableURL = wineserverBinary
        waitProc.arguments = ["-w"]
        waitProc.environment = serverEnv
        waitProc.standardOutput = FileHandle.nullDevice
        waitProc.standardError = FileHandle.nullDevice
        do {
            try waitProc.run()
            let deadline = Date().addingTimeInterval(1.5)
            while waitProc.isRunning && Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if waitProc.isRunning {
                waitProc.terminate()
            }
        } catch {
            Logger.wineKit.debug("wineserver -w failed: \(error.localizedDescription)")
        }
    }

    private static func ensurePersistentServer(for bottle: Bottle, markReady: Bool = true) {
        serverLifecycleLock.lock()
        defer { serverLifecycleLock.unlock() }
        let key = bottleKey(for: bottle.url)
        let desiredMode = bottle.settings.enhancedSync
        let (currentMode, stillAlive) = sessionState.withLock { state -> (EnhancedSync?, Bool) in
            let recordedMode = state.prewarmedSyncModes[key]
            let alive = isPersistentServerAssumedAlive(
                hasRecordedMode: recordedMode == desiredMode,
                activeProgramCount: state.activeProgramCounts[key] ?? 0,
                lastActivity: state.serverLastActivity[key],
                idleTimeout: .seconds(persistentServerIdleTimeoutSeconds - persistentServerRefreshMarginSeconds)
            )
            return (recordedMode, alive)
        }
        guard !(currentMode == desiredMode && stillAlive),
              FileManager.default.isExecutableFile(atPath: wineserverBinary.path(percentEncoded: false)) else {
            return
        }
        if let currentMode, currentMode != desiredMode {
            forceResetServerSynchronously(for: bottle)
        }
        let serverEnv = constructWineServerEnvironment(for: bottle)
        let process = Process()
        process.executableURL = wineserverBinary
        process.arguments = [persistentServerArgument]
        process.environment = serverEnv
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .userInitiated
        do {
            try process.run()
            process.waitUntilExit()
            if process.terminationStatus == 0 {
                sessionState.withLock { state in
                    state.serverLastActivity[key] = .now
                    if markReady {
                        state.prewarmedSyncModes[key] = desiredMode
                    }
                }
            }
        } catch {
            Logger.wineKit.debug("Failed to start persistent wineserver: \(error.localizedDescription)")
        }
    }

    /// 原子登记活跃游戏及其图形后端；同容器运行不同后端时抛出冲突错误阻止双开
    static func acquireActiveProgramSession(for bottleURL: URL, backend: GraphicsBackend) throws {
        let key = bottleKey(for: bottleURL)
        try sessionState.withLock { state in
            let count = state.activeProgramCounts[key] ?? 0
            if count > 0, let running = state.activeBackends[key], running != backend {
                throw WineLaunchError.conflictingActiveBackend(
                    activeBackend: running,
                    requestedBackend: backend
                )
            }
            state.activeProgramCounts[key] = count + 1
            state.activeBackends[key] = backend
            state.serverLastActivity[key] = .now
        }
    }

    static func endActiveProgram(for bottleURL: URL) {
        let key = bottleKey(for: bottleURL)
        let (bottleEmpty, needsRetinaReset, totalRemaining) = sessionState.withLock { state -> (Bool, Bool, Int) in
            let next = max(0, (state.activeProgramCounts[key] ?? 0) - 1)
            var resetNeeded = false
            if next == 0 {
                state.activeProgramCounts.removeValue(forKey: key)
                state.activeBackends.removeValue(forKey: key)
                state.activeRootPIDs.removeValue(forKey: key)
                state.activeSessionRetinaModes.removeValue(forKey: key)
                resetNeeded = state.dirtyRetinaBottles.remove(key) != nil
            } else {
                state.activeProgramCounts[key] = next
            }
            state.serverLastActivity[key] = .now
            return (next == 0, resetNeeded, state.activeProgramCounts.values.reduce(0, +))
        }
        if bottleEmpty {
            WineWindowUpscaler.shared.stopSession(for: bottleURL)
            if needsRetinaReset {
                // 游戏运行期间修改过 RetinaMode，退出后异步清理旧 wineserver，防止残留旧桌面会话
                Task.detached(priority: .utility) {
                    resetServerSynchronously(forBottleURL: bottleURL)
                }
            }
        }
        if totalRemaining == 0 {
            WineAudioActivityTracker.shared.endAll()
            WineAudioForwarder.shared.stop()
        }
    }

    private static func resetServerSynchronously(forBottleURL bottleURL: URL) {
        serverLifecycleLock.lock()
        defer { serverLifecycleLock.unlock() }
        let key = bottleKey(for: bottleURL)
        let hasActive = sessionState.withLock { state -> Bool in
            if (state.activeProgramCounts[key] ?? 0) > 0 {
                return true
            }
            state.prewarmedSyncModes.removeValue(forKey: key)
            state.serverLastActivity.removeValue(forKey: key)
            state.preparedBackends.removeValue(forKey: key)
            state.dirtyRetinaBottles.remove(key)
            state.serverGenerations[key, default: 0] &+= 1
            return false
        }
        guard !hasActive,
              FileManager.default.isExecutableFile(atPath: wineserverBinary.path(percentEncoded: false)) else {
            return
        }
        let serverEnv: [String: String] = [
            "WINEPREFIX": bottleURL.path,
            "WINEDEBUG": "fixme-all",
            "GST_DEBUG": "1",
            "WINEFSYNC": "0"
        ]
        for flag in ["-k", "-w"] {
            let proc = Process()
            proc.executableURL = wineserverBinary
            proc.arguments = [flag]
            proc.environment = serverEnv
            proc.standardOutput = FileHandle.nullDevice
            proc.standardError = FileHandle.nullDevice
            do {
                try proc.run()
                let deadline = Date().addingTimeInterval(1.5)
                while proc.isRunning && Date() < deadline {
                    Thread.sleep(forTimeInterval: 0.02)
                }
                if proc.isRunning {
                    proc.terminate()
                }
            } catch {
                Logger.wineKit.debug("wineserver \(flag) failed: \(error.localizedDescription)")
            }
        }
    }

    public static func generateRunCommand(
        at url: URL, bottle: Bottle, args: String, environment: [String: String]
    ) -> String {
        let launcher = Bundle.main.url(forResource: "GalvadosCmd", withExtension: nil)
            ?? CommandLine.arguments.first.map { URL(filePath: $0) }
        guard let launcher, launcher.lastPathComponent != "Galvados" else { return "false" }
        let metadata = (try? JSONEncoder().encode(environment).base64EncodedString()) ?? ""
        let command = [launcher.path, "launch-program", bottle.url.path, url.path, metadata, "--"]
            .map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            .joined(separator: " ")
        // Program arguments are intentionally shell syntax in the Terminal/shortcut path,
        // but paths and launch metadata above are always passed as literal arguments.
        return args.isEmpty ? command : "\(command) \(args)"
    }

    public static func generateTerminalEnvironmentCommand(bottle: Bottle) -> String {
        var cmd = """
        export PATH=\"\(WhiskyWineInstaller.binFolder.path):$PATH\"
        export WINE=\"wine64\"
        alias wine=\"wine64\"
        alias winecfg=\"wine64 winecfg\"
        alias msiexec=\"wine64 msiexec\"
        alias regedit=\"wine64 regedit\"
        alias regsvr32=\"wine64 regsvr32\"
        alias wineboot=\"wine64 wineboot\"
        alias wineconsole=\"wine64 wineconsole\"
        alias winedbg=\"wine64 winedbg\"
        alias winefile=\"wine64 winefile\"
        alias winepath=\"wine64 winepath\"
        """

        let env = constructWineEnvironment(for: bottle)
        for environment in env.sorted(by: { $0.key < $1.key }) {
            cmd += "\nexport \(environment.key)=\(environment.value.shellSingleQuoted)"
        }

        return cmd
    }

    /// Run a `wineserver` command with the given arguments and return the output result
    private static func runWineserver(_ args: [String], bottle: Bottle) async throws -> String {
        var result: [ProcessOutput] = []

        for await output in try Self.runWineserverProcess(args: args, bottle: bottle, environment: [:]) {
            result.append(output)
        }

        return result.compactMap { output -> String? in
            switch output {
            case .started, .terminated:
                return nil
            case .message(let message), .error(let message):
                return message
            }
        }.joined()
    }

    @discardableResult
    /// Run a `wine` command with the given arguments and return the output result
    public static func runWine(
        _ args: [String], bottle: Bottle?, environment: [String: String] = [:]
    ) async throws -> String {
        try await runWineCommand(args, bottle: bottle, environment: environment).output
    }

    private static func runWineCommand(
        _ args: [String], bottle: Bottle?, environment: [String: String] = [:], executableURL: URL? = nil,
        enhancedCompatibilityMode: Bool = false, preResolvedBackend: GraphicsBackend? = nil
    ) async throws -> (output: String, status: Int32) {
        let wrapperLease = try executableURL.map { try wrapperLaunchLease(for: $0) }
        var result: [String] = []
        var status: Int32 = -1
        let fileHandle = try makeFileHandle()
        fileHandle.writeApplicaitonInfo()
        var environment = environment

        if let bottle {
            fileHandle.writeInfo(for: bottle)
            environment = prepareProgramEnvironment(
                for: bottle, executableURL: executableURL, environment: environment,
                enhancedCompatibilityMode: enhancedCompatibilityMode,
                preResolvedBackend: preResolvedBackend
            )
        }

        for await output in try runWineProcess(
            args: args, environment: environment, directory: executableURL?.deletingLastPathComponent(),
            fileHandle: fileHandle, wrapperLease: wrapperLease
        ) {
            switch output {
            case .started:
                break
            case .terminated(let process):
                status = process.terminationStatus
            case .message(let message), .error(let message):
                result.append(message)
            }
        }

        return (result.joined(), status)
    }

    public static func wineVersion() async throws -> String {
        var output = try await runWine(["--version"], bottle: nil)
        output.replace("wine-", with: "")

        // Deal with WineCX version names
        if let index = output.firstIndex(where: { $0.isWhitespace }) {
            return String(output.prefix(upTo: index))
        }
        return output.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    @discardableResult
    public static func runBatchFile(url: URL, bottle: Bottle) async throws -> String {
        let compatibility = ProgramCompatibilitySettings.load(for: url, in: bottle.url)
        let resolvedBackend = resolveGraphicsBackend(
            for: bottle,
            executableURL: url,
            preferredSelection: compatibility.graphicsBackend ?? .auto
        )
        try acquireActiveProgramSession(for: bottle.url, backend: resolvedBackend)
        defer { endActiveProgram(for: bottle.url) }
        WineAudioActivityTracker.shared.beginProgramSession()

        await WineBottleProvisioning.ensureBottleProvisioned(bottle: bottle)
        try prepareGraphicsBackend(for: bottle, executableURL: url, preResolvedBackend: resolvedBackend)
        let effectiveRetinaMode = await reconcileRetinaModeBeforeLaunch(for: bottle, environment: [:])
        ensurePersistentServer(for: bottle)
        let sharedSaves = beginSharedSaveSession(for: bottle, environment: [:])
        defer { sharedSaves?.finish() }
        sessionState.withLock { state in
            state.activeSessionRetinaModes[bottleKey(for: bottle.url)] = effectiveRetinaMode
        }
        return try await runWineCommand(
            ["cmd", "/c", url.path(percentEncoded: false)], bottle: bottle, executableURL: url,
            enhancedCompatibilityMode: compatibility.isEnabled,
            preResolvedBackend: resolvedBackend
        ).output
    }

    private static func beginSharedSaveSession(
        for bottle: Bottle, environment: [String: String]
    ) -> WineSharedSaves.Session? {
        if let prefix = environment["WINEPREFIX"], prefix != bottle.url.path { return nil }
        do {
            return try WineSharedSaves.begin(bottle: bottle.url)
        } catch {
            Logger.wineKit.error("Could not prepare shared saves: \(error.localizedDescription, privacy: .private)")
            return nil
        }
    }

    public static func killBottle(bottle: Bottle) throws {
        let key = bottleKey(for: bottle.url)
        let steeredPrefix = key + "::"
        let remainingActiveCount = sessionState.withLock { state -> Int in
            state.prewarmedSyncModes.removeValue(forKey: key)
            state.serverLastActivity.removeValue(forKey: key)
            state.prewarmingPaths.remove(key)
            state.activeProgramCounts.removeValue(forKey: key)
            state.activeBackends.removeValue(forKey: key)
            state.activeRootPIDs.removeValue(forKey: key)
            state.activeSessionRetinaModes.removeValue(forKey: key)
            state.dirtyRetinaBottles.remove(key)
            state.preparedBackends.removeValue(forKey: key)
            state.steeredDXVKTargets = state.steeredDXVKTargets.filter { !$0.hasPrefix(steeredPrefix) }
            state.serverGenerations[key, default: 0] &+= 1
            return state.activeProgramCounts.values.reduce(0, +)
        }
        clearRegistryOverlay(bottleURL: bottle.url)
        WineWindowUpscaler.shared.stopSession(for: bottle.url)
        // 仅当全局已无任何容器处于活跃状态时才关闭音频延迟抑制与音频转发
        if remainingActiveCount == 0 {
            WineAudioActivityTracker.shared.endAll()
            WineAudioForwarder.shared.stop()
        }
        Task.detached(priority: .userInitiated) {
            do {
                _ = try await runWineserver(["-k"], bottle: bottle)
            } catch {
                Logger.wineKit.error("Failed to kill bottle: \(error)")
            }
            // 若全局已无活跃游戏，顺带回收已脱离 wineserver 的孤儿运行时进程（如 winedevice.exe）
            let noActiveGames = sessionState.withLock { $0.activeProgramCounts.values.reduce(0, +) == 0 }
            if noActiveGames {
                await terminateRuntimeProcessesImpl(
                    under: WhiskyWineInstaller.libraryFolder,
                    graceDelay: .milliseconds(200)
                )
            }
        }
    }

    private static func clearAllSessionState() {
        sessionState.withLock { state in
            state.prewarmingPaths.removeAll()
            state.prewarmedSyncModes.removeAll()
            state.serverLastActivity.removeAll()
            state.activeProgramCounts.removeAll()
            state.activeBackends.removeAll()
            state.activeRootPIDs.removeAll()
            state.activeSessionRetinaModes.removeAll()
            state.dirtyRetinaBottles.removeAll()
            state.preparedBackends.removeAll()
            state.steeredDXVKTargets.removeAll()
            state.registryOverlay.removeAll()
            for key in state.serverGenerations.keys {
                state.serverGenerations[key, default: 0] &+= 1
            }
        }
        WineWindowUpscaler.shared.stopAll()
        WineAudioActivityTracker.shared.endAll()
        WineAudioForwarder.shared.stop()
    }

    static func runtimePrefixes(under libraryFolder: URL) -> [String] {
        let wineRoot = libraryFolder.appending(path: "Wine", directoryHint: .isDirectory)
        func ensureTrailingSlash(_ path: String) -> String {
            path.hasSuffix("/") ? path : path + "/"
        }
        let standardized = ensureTrailingSlash(wineRoot.standardizedFileURL.path(percentEncoded: false))
        let resolved = ensureTrailingSlash(wineRoot.resolvingSymlinksInPath().path(percentEncoded: false))
        return standardized == resolved ? [standardized] : [standardized, resolved]
    }

    static func isRuntimeProcessPath(_ processPath: String, under libraryFolder: URL) -> Bool {
        matchesRuntimePrefixes(processPath, prefixes: runtimePrefixes(under: libraryFolder))
    }

    static func matchesRuntimePrefixes(_ processPath: String, prefixes: [String]) -> Bool {
        guard !processPath.isEmpty else { return false }
        let processURL = URL(filePath: processPath)
        let normalizedProcess = processURL.standardizedFileURL.path(percentEncoded: false)
        if prefixes.contains(where: { normalizedProcess.hasPrefix($0) }) {
            return true
        }
        // 仅当路径处于常见系统符号链接前缀或含 Wine 目录段时再执行 realpath，避免对全部无关系统进程做 syscall
        if normalizedProcess.hasPrefix("/var/") || normalizedProcess.hasPrefix("/tmp/")
            || normalizedProcess.hasPrefix("/etc/") || normalizedProcess.contains("/Wine/") {
            let resolvedProcess = processURL.resolvingSymlinksInPath().path(percentEncoded: false)
            return prefixes.contains { resolvedProcess.hasPrefix($0) }
        }
        return false
    }

    /// 退出前同步终止所有容器及运行时目录下残留的 Wine 进程
    public static func terminateAllSynchronously(
        bottles: [Bottle],
        under libraryFolder: URL = WhiskyWineInstaller.libraryFolder
    ) {
        clearAllSessionState()
        let environments = bottles.map { constructWineServerEnvironment(for: $0) }
        runWineserverKillsConcurrently(environments: environments, timeout: 0.8)
        terminateRuntimeProcessesSynchronously(
            under: libraryFolder,
            graceInterval: 0.25,
            sigtermTimeout: 0.35
        )
    }

    /// 异步并发终止所有容器，并回收脱离 wineserver 的运行时残留进程
    public static func terminateAll(
        bottles: [Bottle],
        under libraryFolder: URL = WhiskyWineInstaller.libraryFolder
    ) async {
        clearAllSessionState()
        let environments = bottles.map { constructWineServerEnvironment(for: $0) }
        runWineserverKillsConcurrently(environments: environments, timeout: 0.8)
        await terminateRuntimeProcessesImpl(under: libraryFolder, graceDelay: .milliseconds(250))
    }

    static func terminateRuntimeProcessesSynchronously(
        under libraryFolder: URL = WhiskyWineInstaller.libraryFolder,
        graceInterval: TimeInterval = 0.25,
        sigtermTimeout: TimeInterval = 0.35
    ) {
        let prefixes = runtimePrefixes(under: libraryFolder)
        var targets = matchingRuntimePIDs(prefixes: prefixes)
        guard !targets.isEmpty else { return }

        if graceInterval > 0 {
            let remainingAfterGrace = waitUntilRuntimeProcessesExitSynchronously(
                targets: targets,
                prefixes: prefixes,
                timeout: graceInterval
            )
            // 若在 wineserver 宽限期内原进程未全退或有新衍生子进程，刷新一次完整列表后发送 SIGTERM
            targets = remainingAfterGrace.isEmpty ? [] : matchingRuntimePIDs(prefixes: prefixes)
            guard !targets.isEmpty else { return }
        }

        for pid in targets {
            _ = kill(pid, SIGTERM)
        }
        let survivors = waitUntilRuntimeProcessesExitSynchronously(
            targets: targets,
            prefixes: prefixes,
            timeout: sigtermTimeout
        )
        sendSigKillToRemainingRuntimeProcesses(targets: survivors, prefixes: prefixes)

        // 补扫最多 2 轮，清理晚退出或刚由守护服务派生的孤儿 Wine 进程
        for _ in 0..<2 {
            let leftovers = matchingRuntimePIDs(prefixes: prefixes)
            guard !leftovers.isEmpty else { return }
            sendSigKillToRemainingRuntimeProcesses(targets: leftovers, prefixes: prefixes)
            _ = waitUntilRuntimeProcessesExitSynchronously(
                targets: leftovers,
                prefixes: prefixes,
                timeout: 0.15
            )
        }
    }

    /// 清理当前 Galvados 运行时目录下拉起的所有进程（包含脱离 wineserver 的孤儿 winedevice.exe / 游戏进程）
    public static func terminateRuntimeProcesses(
        under libraryFolder: URL = WhiskyWineInstaller.libraryFolder,
        graceDelay: Duration = .milliseconds(350)
    ) async {
        clearAllSessionState()
        await terminateRuntimeProcessesImpl(under: libraryFolder, graceDelay: graceDelay)
    }

    private static func terminateRuntimeProcessesImpl(
        under libraryFolder: URL,
        graceDelay: Duration
    ) async {
        let prefixes = runtimePrefixes(under: libraryFolder)
        var targets = matchingRuntimePIDs(prefixes: prefixes)
        guard !targets.isEmpty else { return }

        // 给刚刚发出的 wineserver -k 留出短暂落盘退出窗口，进程已全退时提前返回
        let remainingAfterGrace = await waitUntilRuntimeProcessesExit(
            targets: targets,
            prefixes: prefixes,
            timeout: graceDelay
        )
        guard !remainingAfterGrace.isEmpty else { return }
        targets = matchingRuntimePIDs(prefixes: prefixes)
        guard !targets.isEmpty else { return }

        for pid in targets {
            _ = kill(pid, SIGTERM)
        }

        let survivors = await waitUntilRuntimeProcessesExit(
            targets: targets,
            prefixes: prefixes,
            timeout: graceDelay
        )
        sendSigKillToRemainingRuntimeProcesses(targets: survivors, prefixes: prefixes)

        // 补扫最多 2 轮，清理晚退出或刚由守护服务派生的孤儿 Wine 进程
        for _ in 0..<2 {
            let leftovers = matchingRuntimePIDs(prefixes: prefixes)
            guard !leftovers.isEmpty else { return }
            sendSigKillToRemainingRuntimeProcesses(targets: leftovers, prefixes: prefixes)
            _ = await waitUntilRuntimeProcessesExit(
                targets: leftovers,
                prefixes: prefixes,
                timeout: .milliseconds(150)
            )
        }
    }

    private static func remainingRuntimePIDs(in targets: [pid_t], prefixes: [String]) -> [pid_t] {
        targets.filter { pid in
            guard let path = processExecutablePath(pid: pid) else { return false }
            return matchesRuntimePrefixes(path, prefixes: prefixes)
        }
    }

    private static func waitUntilRuntimeProcessesExitSynchronously(
        targets: [pid_t],
        prefixes: [String],
        timeout: TimeInterval,
        step: TimeInterval = 0.02
    ) -> [pid_t] {
        var remaining = targets
        let deadline = Date().addingTimeInterval(timeout)
        while !remaining.isEmpty && Date() < deadline {
            Thread.sleep(forTimeInterval: step)
            remaining = remainingRuntimePIDs(in: remaining, prefixes: prefixes)
        }
        return remaining
    }

    private static func waitUntilRuntimeProcessesExit(
        targets: [pid_t],
        prefixes: [String],
        timeout: Duration,
        step: Duration = .milliseconds(20)
    ) async -> [pid_t] {
        var remaining = targets
        let deadline = ContinuousClock.now + timeout
        while !remaining.isEmpty && ContinuousClock.now < deadline {
            try? await Task.sleep(for: step)
            remaining = remainingRuntimePIDs(in: remaining, prefixes: prefixes)
        }
        return remaining
    }

    private static func sendSigKillToRemainingRuntimeProcesses(targets: [pid_t], prefixes: [String]) {
        for pid in targets {
            // 二次确认 PID 仍属于 Galvados 运行时路径再补发 SIGKILL，避免内核快速复用 PID 造成误杀
            guard let currentPath = processExecutablePath(pid: pid),
                  matchesRuntimePrefixes(currentPath, prefixes: prefixes) else {
                continue
            }
            _ = kill(pid, SIGKILL)
        }
    }

    /// 枚举当前系统全部活跃 PID（注意 proc_listallpids 返回值为 PID 数量，而非字节数）
    static func listAllProcessIDs() -> [pid_t] {
        let estimatedCount = proc_listallpids(nil, 0)
        guard estimatedCount > 0 else { return [] }
        let capacity = Int(estimatedCount) + 128
        var pids = [pid_t](repeating: 0, count: capacity)
        let actualCount = pids.withUnsafeMutableBufferPointer { buffer in
            proc_listallpids(buffer.baseAddress, Int32(buffer.count * MemoryLayout<pid_t>.stride))
        }
        guard actualCount > 0 else { return [] }
        return Array(pids.prefix(min(Int(actualCount), pids.count)))
    }

    private static func matchingRuntimePIDs(prefixes: [String]) -> [pid_t] {
        let selfPID = getpid()
        var matched: [pid_t] = []
        for pid in listAllProcessIDs() where pid > 0 && pid != selfPID {
            if let path = processExecutablePath(pid: pid),
               matchesRuntimePrefixes(path, prefixes: prefixes) {
                matched.append(pid)
            }
        }
        return matched
    }

    static func processExecutablePath(pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: 4096)
        let length = buffer.withUnsafeMutableBufferPointer { ptr in
            proc_pidpath(pid, ptr.baseAddress, UInt32(ptr.count))
        }
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    static func restartServer(bottle: Bottle) async {
        let key = bottleKey(for: bottle.url)
        let steeredPrefix = key + "::"
        sessionState.withLock { state in
            state.prewarmedSyncModes.removeValue(forKey: key)
            state.serverLastActivity.removeValue(forKey: key)
            state.preparedBackends.removeValue(forKey: key)
            state.dirtyRetinaBottles.remove(key)
            state.steeredDXVKTargets = state.steeredDXVKTargets.filter { !$0.hasPrefix(steeredPrefix) }
            state.serverGenerations[key, default: 0] &+= 1
        }
        _ = try? await runWineserver(["-k"], bottle: bottle)
        _ = try? await runWineserver(["-w"], bottle: bottle)
    }

    public static func isDXMTAvailable() -> Bool {
        let d3d11 = dxmtFolder.appending(path: "x64").appending(path: "d3d11.dll")
        return FileManager.default.fileExists(atPath: d3d11.path(percentEncoded: false))
            && (try? isNativePE(d3d11)) == true
    }

    static func isNativePE(_ url: URL) throws -> Bool {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0x40)
        guard let marker = try handle.read(upToCount: 16), marker.count == 16 else {
            return false
        }
        return marker != builtinMarker
    }

    static func carriesBuiltinMarker(_ url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: 0x40)) != nil,
              let marker = try? handle.read(upToCount: 16)
        else { return false }
        return marker == builtinMarker
    }

    static func stripBuiltinMarker(at fileURL: URL) throws {
        guard FileManager.default.fileExists(atPath: fileURL.path(percentEncoded: false)) else { return }
        let handle = try FileHandle(forUpdating: fileURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: 0x40)
        try handle.write(contentsOf: strippedDosStubBytes)
    }

    static func isStrippedCopy(_ deployed: URL, of original: URL) -> Bool {
        guard FileManager.default.fileExists(atPath: deployed.path(percentEncoded: false)),
              (try? isNativePE(deployed)) == true,
              let deployedSize = try? deployed.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              let sourceSize = try? original.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              deployedSize == sourceSize,
              deployedSize >= 0x50,
              let existing = try? Data(contentsOf: deployed, options: .mappedIfSafe),
              let source = try? Data(contentsOf: original, options: .mappedIfSafe)
        else { return false }
        let window = 0x40 ..< 0x50
        return existing[..<window.lowerBound] == source[..<window.lowerBound]
            && existing[window.upperBound...] == source[window.upperBound...]
    }

    public static func isDXVKAvailable() -> Bool {
        let d3d11 = dxvkFolder.appending(path: "x64").appending(path: "d3d11.dll")
        return FileManager.default.fileExists(atPath: d3d11.path(percentEncoded: false))
    }

    /// Chromium / CEF / Electron front-ends fail swapchain creation under DXMT/D3DMetal and require DXVK.
    private static func shouldSteerToDXVK(executableURL: URL?, dxvkAvailable: Bool? = nil) -> Bool {
        guard let executableURL else { return false }

        let name = executableURL.lastPathComponent.lowercased()
        let steeredLaunchers: Set<String> = [
            "steam.exe", "epicgameslauncher.exe", "eadesktop.exe",
            "battle.net.exe", "galaxyclient.exe", "upc.exe"
        ]
        var matchesSteeredPattern = steeredLaunchers.contains(name)
        if !matchesSteeredPattern {
            let dir = executableURL.deletingLastPathComponent()
            let cefDLL = dir.appending(path: "libcef.dll").path(percentEncoded: false)
            let electronAsar = dir.appending(path: "resources").appending(path: "app.asar").path(percentEncoded: false)
            matchesSteeredPattern = FileManager.default.fileExists(atPath: cefDLL)
                || FileManager.default.fileExists(atPath: electronAsar)
        }
        guard matchesSteeredPattern else { return false }
        return dxvkAvailable ?? isDXVKAvailable()
    }

    private static func graphicImportsCacheKey(for executableURL: URL) -> GraphicImportsCacheKey? {
        let path = executableURL.standardizedFileURL.path(percentEncoded: false)
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return GraphicImportsCacheKey(
            path: path,
            inode: UInt64(info.st_ino),
            size: Int64(info.st_size),
            mtimeSec: info.st_mtimespec.tv_sec,
            mtimeNsec: info.st_mtimespec.tv_nsec
        )
    }

    private static func collectGraphicImports(for executableURL: URL) -> Set<String> {
        guard executableURL.pathExtension.lowercased() == "exe" else {
            return []
        }
        let cacheKey = graphicImportsCacheKey(for: executableURL)
        if let cacheKey, let cached = graphicImportsCache.withLock({ $0[cacheKey] }) {
            return cached
        }
        guard let primaryPE = try? PEFile(url: executableURL),
              let primaryImports = try? primaryPE.staticImports() else {
            return []
        }
        var collected = primaryImports.dllNames
        let directory = executableURL.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        var localDLLs: [String: URL] = [:]
        for entry in entries where entry.pathExtension.lowercased() == "dll" {
            localDLLs[entry.lastPathComponent.lowercased()] = entry
        }
        if localDLLs["unityplayer.dll"] != nil {
            collected.insert("unityplayer.dll")
        }
        var inspected = 0
        for importedName in primaryImports.dllNames.sorted() where inspected < 8 {
            guard let localURL = localDLLs[importedName] else { continue }
            inspected += 1
            if let localPE = try? PEFile(url: localURL),
               let localImports = try? localPE.staticImports() {
                collected.formUnion(localImports.dllNames)
            }
        }
        if let cacheKey {
            let snapshot = collected
            graphicImportsCache.withLock { cache in
                if cache.count >= 128 {
                    cache.removeAll(keepingCapacity: true)
                }
                cache[cacheKey] = snapshot
            }
        }
        return collected
    }

    /// 按可执行文件静态图形依赖和本地引擎 DLL 自动推荐最佳渲染后端
    public static func recommendGraphicsBackend(
        for executableURL: URL?,
        d3dMetalAvailable: Bool? = nil,
        dxmtAvailable: Bool? = nil,
        dxvkAvailable: Bool? = nil
    ) -> GraphicsBackend {
        // 按需延迟求值各后端可用性，避免无参数工具调用或已命中的路径触发多余磁盘读取
        func hasDXVK() -> Bool { dxvkAvailable ?? Wine.isDXVKAvailable() }
        func hasDXMT() -> Bool { dxmtAvailable ?? Wine.isDXMTAvailable() }
        func hasD3DMetal() -> Bool { d3dMetalAvailable ?? WhiskyWineInstaller.isD3DMetalInstalled() }

        if shouldSteerToDXVK(executableURL: executableURL, dxvkAvailable: dxvkAvailable) {
            return .dxvk
        }

        let imports = executableURL.map(collectGraphicImports(for:)) ?? []
        if imports.contains("d3d12.dll") {
            if hasD3DMetal() { return .d3dMetal }
            if hasDXMT() { return .dxmt }
            return hasDXVK() ? .dxvk : .wined3d
        }

        let dx10Or11DLLs: Set<String> = ["d3d11.dll", "d3d10.dll", "d3d10core.dll", "dxgi.dll", "unityplayer.dll"]
        if !imports.isDisjoint(with: dx10Or11DLLs) {
            if hasDXMT() { return .dxmt }
            if hasD3DMetal() { return .d3dMetal }
            return hasDXVK() ? .dxvk : .wined3d
        }

        let hasDX9 = imports.contains("d3d9.dll")
            || imports.contains(where: { $0.hasPrefix("d3dx9_") && $0.hasSuffix(".dll") })
        if hasDX9 {
            return hasDXVK() ? .dxvk : .wined3d
        }

        let legacyOrGLDLLs: Set<String> = ["ddraw.dll", "d3d8.dll", "opengl32.dll"]
        if !imports.isDisjoint(with: legacyOrGLDLLs) {
            return .wined3d
        }

        if hasDXMT() { return .dxmt }
        return hasDXVK() ? .dxvk : .wined3d
    }

    public static func resolveGraphicsBackend(
        for bottle: Bottle,
        executableURL: URL? = nil,
        preferredSelection: ProgramGraphicsBackend? = nil
    ) -> GraphicsBackend {
        let selection = preferredSelection
            ?? executableURL.map { ProgramCompatibilitySettings.load(for: $0, in: bottle.url).graphicsBackend ?? .auto }
            ?? .auto
        switch selection {
        case .auto:
            return recommendGraphicsBackend(for: executableURL)
        case .d3dMetal:
            if WhiskyWineInstaller.isD3DMetalInstalled() {
                return .d3dMetal
            }
            return recommendGraphicsBackend(for: executableURL, d3dMetalAvailable: false)
        case .dxmt:
            if isDXMTAvailable() {
                return .dxmt
            }
            return isDXVKAvailable() ? .dxvk : .wined3d
        case .dxvk:
            return isDXVKAvailable() ? .dxvk : .wined3d
        case .wined3d:
            return .wined3d
        }
    }

    public static func prepareGraphicsBackend(
        for bottle: Bottle,
        executableURL: URL? = nil,
        preResolvedBackend: GraphicsBackend? = nil
    ) throws {
        _ = try prepareGraphicsBackendReturningSteered(
            for: bottle,
            executableURL: executableURL,
            preResolvedBackend: preResolvedBackend
        )
    }

    @discardableResult
    private static func prepareGraphicsBackendReturningSteered(
        for bottle: Bottle,
        executableURL: URL? = nil,
        preResolvedBackend: GraphicsBackend? = nil
    ) throws -> Bool {
        let resolved = preResolvedBackend ?? resolveGraphicsBackend(for: bottle, executableURL: executableURL)
        let steered = (resolved == .d3dMetal && shouldSteerToDXVK(executableURL: executableURL))
        let key = bottleKey(for: bottle.url)
        let targetState = PreparedBackendKey(backend: resolved, metalFX: bottle.settings.metalFX)
        let system32D3D11 = bottle.url.appending(path: "drive_c").appending(path: "windows")
            .appending(path: "system32").appending(path: "d3d11.dll")

        if !steered,
           sessionState.withLock({ $0.preparedBackends[key] == targetState }),
           FileManager.default.fileExists(atPath: system32D3D11.path(percentEncoded: false)) {
            return false
        }

        switch resolved {
        case .d3dMetal:
            if steered {
                try enableDXVK(bottle: bottle, preserveMetalFX: true)
                GPTKImporter.seedInterposerPlaceholders(inBottle: bottle.url)
                applyMetalFX(bottle: bottle, backend: .d3dMetal)
            } else {
                try enableD3DMetal(bottle: bottle)
            }
        case .dxmt:
            try enableDXMT(bottle: bottle)
        case .dxvk:
            try enableDXVK(bottle: bottle)
        case .wined3d:
            restoreBuiltinD3D(bottle: bottle)
            applyMetalFX(bottle: bottle, backend: .wined3d)
        }

        sessionState.withLock { state in
            if steered {
                state.preparedBackends.removeValue(forKey: key)
            } else {
                state.preparedBackends[key] = targetState
            }
        }
        return steered
    }

    public static func enableD3DMetal(bottle: Bottle) throws {
        restoreBuiltinD3D(bottle: bottle, ensurePlaceholdersExist: true)
        GPTKImporter.seedInterposerPlaceholders(inBottle: bottle.url)
        applyMetalFX(bottle: bottle, backend: .d3dMetal)
    }

    public static func applyMetalFX(
        bottle: Bottle,
        backend: GraphicsBackend,
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder
    ) {
        if backend == .d3dMetal, bottle.settings.metalFX {
            GPTKImporter.seedMetalFXBridgePlaceholder(inBottle: bottle.url, fromLibraryFolder: libraryFolder)
            seedNGXModelConfig(inBottle: bottle.url)
        } else {
            GPTKImporter.clearMetalFXBridgePlaceholder(inBottle: bottle.url)
        }
    }

    private static let ngxModelConfigPath = ["drive_c", "ProgramData", "NVIDIA", "NGX", "models"]

    static func seedNGXModelConfig(inBottle bottle: URL) {
        let fileManager = FileManager.default
        let folder = ngxModelConfigPath.reduce(bottle) { $0.appending(path: $1) }
        let config = folder.appending(path: "nvngx_config.txt")
        guard !fileManager.fileExists(atPath: config.path(percentEncoded: false)) else { return }
        try? fileManager.createDirectory(at: folder, withIntermediateDirectories: true)
        try? "[global]\nversion = 1\n".write(to: config, atomically: true, encoding: .utf8)
    }

    public static func enableDXMT(bottle: Bottle) throws {
        let fileManager = FileManager.default
        let windowsDir = bottle.url.appending(path: "drive_c").appending(path: "windows")
        let system32 = windowsDir.appending(path: "system32")
        let syswow64 = windowsDir.appending(path: "syswow64")
        let dxmtDLLs = ["d3d11.dll", "dxgi.dll", "d3d10core.dll", "winemetal.dll"]

        let x64Payload = dxmtFolder.appending(path: "x64")
        for name in dxmtDLLs {
            try fileManager.installFileIfContentDiffers(
                at: system32.appending(path: name),
                from: x64Payload.appending(path: name)
            )
        }
        restoreBuiltinDLLIfNative("d3d9.dll", in: system32, arch: "x86_64-windows")

        if fileManager.fileExists(atPath: syswow64.path(percentEncoded: false)) {
            let x32Payload = dxmtFolder.appending(path: "x32")
            for name in dxmtDLLs {
                try fileManager.installFileIfContentDiffers(
                    at: syswow64.appending(path: name),
                    from: x32Payload.appending(path: name)
                )
            }
            restoreBuiltinDLLIfNative("d3d9.dll", in: syswow64, arch: "i386-windows")
        }
        applyMetalFX(bottle: bottle, backend: .dxmt)
    }

    public static func enableDXVK(bottle: Bottle, preserveMetalFX: Bool = false) throws {
        let windowsDir = bottle.url.appending(path: "drive_c").appending(path: "windows")
        let system32 = windowsDir.appending(path: "system32")
        let syswow64 = windowsDir.appending(path: "syswow64")

        try FileManager.default.replaceDLLs(
            in: system32,
            withContentsIn: Wine.dxvkFolder.appending(path: "x64")
        )

        if FileManager.default.fileExists(atPath: syswow64.path(percentEncoded: false)) {
            try FileManager.default.replaceDLLs(
                in: syswow64,
                withContentsIn: Wine.dxvkFolder.appending(path: "x32")
            )
        }
        // 在 x64 与 x32 DLL 均复制完成后统一对账并清理残留原生 dxgi.dll
        reconcileDXGIForDXVK(prefixRoot: bottle.url)
        if !preserveMetalFX {
            applyMetalFX(bottle: bottle, backend: .dxvk)
        }
    }

    static func reconcileDXGIForDXVK(
        prefixRoot: URL,
        gptkPayloadIsDeployed: Bool = GPTKImporter.isDeployed(),
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder,
        store: URL = GPTKImporter.storeFolder
    ) {
        guard gptkPayloadIsDeployed else {
            removeStaleNativeDXGI(prefixRoot: prefixRoot, libraryFolder: libraryFolder)
            return
        }
        removeStaleNativeDXGI(prefixRoot: prefixRoot, libraryFolder: libraryFolder, directories: ["syswow64"])
        deployCleanDXGI(
            prefixRoot: prefixRoot,
            source: WineD3DSource.resolve("dxgi.dll", libraryFolder: libraryFolder, store: store)
        )
    }

    static func removeStaleNativeDXGI(
        prefixRoot: URL,
        libraryFolder: URL = WhiskyWineInstaller.libraryFolder,
        directories: Set<String> = ["system32", "syswow64"]
    ) {
        let fileManager = FileManager.default
        let builtinDirs = ["system32": "x86_64-windows", "syswow64": "i386-windows"]
        for (dir, arch) in builtinDirs where directories.contains(dir) {
            let dxgi = prefixRoot.appending(path: "drive_c").appending(path: "windows")
                .appending(path: dir).appending(path: "dxgi.dll")
            guard fileManager.fileExists(atPath: dxgi.path(percentEncoded: false)),
                  (try? isNativePE(dxgi)) == true
            else { continue }
            try? fileManager.removeItem(at: dxgi)
            let builtin = libraryFolder.appending(path: "Wine").appending(path: "lib")
                .appending(path: "wine").appending(path: arch).appending(path: "dxgi.dll")
            if fileManager.fileExists(atPath: builtin.path(percentEncoded: false)) {
                try? fileManager.copyItem(at: builtin, to: dxgi)
            }
        }
    }

    static func deployCleanDXGI(prefixRoot: URL, source: WineD3DSource) {
        let sys32DXGI = prefixRoot.appending(path: "drive_c").appending(path: "windows")
            .appending(path: "system32").appending(path: "dxgi.dll")
        let sourceURL: URL
        switch source {
        case let .libWine(url), let .originals(url):
            sourceURL = url
        case .unavailable:
            return
        }
        try? installStrippedCopy(at: sys32DXGI, from: sourceURL)
    }

    private static func restoreBuiltinD3D(bottle: Bottle, ensurePlaceholdersExist: Bool = false) {
        let windowsDir = bottle.url.appending(path: "drive_c").appending(path: "windows")
        let system32 = windowsDir.appending(path: "system32")
        let syswow64 = windowsDir.appending(path: "syswow64")
        let dlls = ensurePlaceholdersExist
            ? ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "d3d9.dll", "d3d12.dll"]
            : ["d3d10core.dll", "d3d11.dll", "dxgi.dll", "d3d9.dll"]
        let hasSyswow64 = FileManager.default.fileExists(atPath: syswow64.path(percentEncoded: false))
        for dll in dlls {
            restoreBuiltinDLLIfNative(
                dll, in: system32, arch: "x86_64-windows",
                createIfMissing: ensurePlaceholdersExist
            )
            if hasSyswow64 {
                restoreBuiltinDLLIfNative(
                    dll, in: syswow64, arch: "i386-windows",
                    createIfMissing: ensurePlaceholdersExist
                )
            }
        }
    }

    private static func restoreBuiltinDLLIfNative(
        _ dllName: String, in directory: URL, arch: String, createIfMissing: Bool = false
    ) {
        let fileManager = FileManager.default
        let target = directory.appending(path: dllName)
        let exists = fileManager.fileExists(atPath: target.path(percentEncoded: false))
        if exists {
            guard (try? isNativePE(target)) == true else { return }
        } else if !createIfMissing {
            return
        }
        let builtin = wineLibFolder.appending(path: arch).appending(path: dllName)
        guard fileManager.fileExists(atPath: builtin.path(percentEncoded: false)) else { return }
        if exists {
            try? fileManager.removeItem(at: target)
        }
        try? fileManager.copyItem(at: builtin, to: target)
    }

    /// Win32u uses this per-app key even on macOS.
    static func displayModesetRegistryPath(for executableURL: URL) -> (section: String, key: String)? {
        guard executableURL.pathExtension.lowercased() == "exe" else { return nil }
        let name = executableURL.lastPathComponent.lowercased()
        guard !name.contains("\\"), name.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        let section = ["Software", "Wine", "AppDefaults", name, "X11 Driver"].joined(separator: "\\")
        return (section, "HKCU\\" + section)
    }

    /// Never replace a value set outside Galvados.
    private static func applyDisplayModeset(for executableURL: URL, bottle: Bottle, enabled: Bool) async {
        guard let path = displayModesetRegistryPath(for: executableURL) else { return }
        let prefix = bottle.url.standardizedFileURL.resolvingSymlinksInPath()
        let receipt = ProgramCompatibilitySettings.modesetReceiptURL(for: executableURL, in: prefix)
        let fm = FileManager.default
        guard enabled || fm.fileExists(atPath: receipt.path) else { return }
        let directory = receipt.deletingLastPathComponent()
        guard let folder = try? directory.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
              folder.isDirectory == true, folder.isSymbolicLink == false else { return }
        do {
            let lock = try SharedSaveFileLock(at: receipt.appendingPathExtension("lock"), mode: .serialized)
            defer { lock.close() }
            let receiptInfo = try? receipt.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            let hasReceipt = receiptInfo?.isRegularFile == true && receiptInfo?.isSymbolicLink == false
            if !hasReceipt {
                guard enabled, receiptInfo?.isSymbolicLink != true, !fm.fileExists(atPath: receipt.path) else { return }
            }
            let value = "EmulateModeset"
            if enabled, readLocalRegistryValue(
                bottle: bottle, hiveFile: "user.reg", fullKey: path.key, section: path.section, name: value, type: .string
            ) != nil { return }
            try await updateDisplayModeset(bottle: bottle, key: path.key, value: value, receipt: receipt, enabled: enabled)
        } catch {
            Logger.wineKit.error("Could not apply display mode setting: \(error.localizedDescription, privacy: .private)")
        }
    }

    private static func updateDisplayModeset(
        bottle: Bottle, key: String, value: String, receipt: URL, enabled: Bool
    ) async throws {
        // Wine treats a leading 'y' as true. The suffix lets us identify values we own for rollback.
        let managed = "y:Galvados"
        let locale = ["LANG": "en_US.UTF-8", "LC_ALL": "en_US.UTF-8"]
        let result = try await runWineCommand(["reg", "query", key, "-v", value], bottle: bottle, environment: locale)
        let missing = result.status == 1 && result.output.contains("Unable to find the specified registry ")
        guard result.status == 0 || missing else { throw WineInterfaceError.commandFailed(result.status) }
        if enabled {
            guard missing else { return }
            try await addRegistryKey(bottle: bottle, key: key, name: value, data: managed, type: .string)
            do {
                try Data().write(to: receipt, options: .atomic)
            } catch {
                // 若凭据写入失败则尝试回滚注册表，避免下次无法感知曾经接管
                _ = try? await runWineCommand(["reg", "delete", key, "-v", value, "-f"], bottle: bottle)
                setRegistryOverlay(bottleURL: bottle.url, key: key, name: value, entry: .deleted)
                throw error
            }
        } else {
            if result.status == 0, result.output.split(whereSeparator: \.isNewline).contains(where: { line in
                line.split(whereSeparator: \.isWhitespace).map(String.init) == [value, "REG_SZ", managed]
            }) {
                let deletion = try await runWineCommand(["reg", "delete", key, "-v", value, "-f"], bottle: bottle)
                guard deletion.status == 0 else { throw WineInterfaceError.commandFailed(deletion.status) }
                setRegistryOverlay(bottleURL: bottle.url, key: key, name: value, entry: .deleted)
            }
            try FileManager.default.removeItem(at: receipt)
        }
    }

    private static func writeSteeredDXVKAppDefaults(for executableURL: URL, bottle: Bottle) async throws {
        var targets = [executableURL.lastPathComponent]
        let knownHelpers = [
            "steam.exe", "steamwebhelper.exe",
            "EpicGamesLauncher.exe", "EpicWebHelper.exe",
            "EADesktop.exe", "EABackgroundService.exe",
            "Battle.net.exe", "Battle.net Helper.exe",
            "GalaxyClient.exe", "GalaxyClient Helper.exe",
            "upc.exe", "UplayWebCore.exe"
        ]
        var seen = Set(targets.map { $0.lowercased() })
        for helper in knownHelpers where seen.insert(helper.lowercased()).inserted {
            targets.append(helper)
        }

        let key = bottleKey(for: bottle.url)
        let targetKeys = targets.map { "\(key)::\($0.lowercased())" }
        // 若本进程内已为相同容器与可执行目标导入过 DXVK AppDefaults，跳过重复的 reg import 启动开销
        let alreadyApplied = sessionState.withLock { state in
            targetKeys.allSatisfy { state.steeredDXVKTargets.contains($0) }
        }
        guard !alreadyApplied else { return }

        var lines = ["Windows Registry Editor Version 5.00", ""]
        for exe in targets {
            lines.append(#"[HKEY_CURRENT_USER\Software\Wine\AppDefaults\\#(exe)\DllOverrides]"#)
            lines.append(#""d3d9"="n,b""#)
            lines.append(#""d3d10core"="n,b""#)
            lines.append(#""d3d11"="n,b""#)
            lines.append(#""dxgi"="n,b""#)
            lines.append(#""d3d12"="""#)
            lines.append(#""nvapi64"="""#)
            lines.append(#""nvapi"="""#)
            lines.append(#""nvngx"="""#)
            lines.append("")
        }
        let document = lines.joined(separator: "\r\n")
        let regURL = FileManager.default.temporaryDirectory
            .appending(path: "whisky-dxvk-launcher-\(UUID().uuidString).reg")
        try ("\u{FEFF}" + document).write(to: regURL, atomically: true, encoding: .utf16LittleEndian)
        defer { try? FileManager.default.removeItem(at: regURL) }
        let importResult = try await runWineCommand(
            ["reg", "import", regURL.path(percentEncoded: false)],
            bottle: bottle
        )
        if importResult.status == 0 {
            sessionState.withLock { state in
                for targetKey in targetKeys {
                    state.steeredDXVKTargets.insert(targetKey)
                }
            }
        }
    }

    private static func wrapperLaunchLease(for executable: URL) throws -> SharedSaveFileLock {
        try WineLegacyWrapperInstaller.directoryLock(for: executable.deletingLastPathComponent(), mode: .shared)
    }

    /// Apply detected graphics wrappers and prepare the per-launch WinMM override.
    private static func prepareProgramEnvironment(
        for bottle: Bottle,
        executableURL: URL?,
        environment: [String: String],
        enhancedCompatibilityMode: Bool = false,
        preResolvedBackend: GraphicsBackend? = nil
    ) -> [String: String] {
        let useLocalWrappers = enhancedCompatibilityMode && (environment["WINEPREFIX"] ?? bottle.url.path) == bottle.url.path
        let wrappers = if useLocalWrappers, let executableURL {
            (try? WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executableURL)) ?? []
        } else {
            [String]()
        }
        var result = constructWineEnvironment(
            for: bottle,
            executableURL: executableURL,
            environment: environment,
            localWrappers: wrappers,
            preResolvedBackend: preResolvedBackend
        )
        guard useLocalWrappers, let executableURL else { return result }

        let overrides = result["WINEDLLOVERRIDES"]
        let autoEnable = !WineWinMMBridge.overridesExplicitlyConfigureWinMM(overrides)
            && WineWinMMBridge.hasLocalWinMMProxy(for: executableURL)
        guard autoEnable || WineWinMMBridge.overridesRequestNativeWinMM(overrides) else { return result }
        do {
            try WineWinMMBridge.ensureBridgeDeployed(inBottle: bottle.url)
            if autoEnable {
                result["WINEDLLOVERRIDES"] = WineWinMMBridge.mergeDLLOverrides(overrides, appending: "winmm=n,b")
            }
        } catch {
            // Keep explicit overrides. For automatic detection, fall back to the builtin
            // instead of loading a proxy without a working system WinMM bridge.
            Logger.wineKit.error("Failed to prepare WinMM compatibility bridge: \(error.localizedDescription)")
            if autoEnable {
                result["WINEDLLOVERRIDES"] = WineWinMMBridge.mergeDLLOverrides(overrides, appending: "winmm=b")
            }
        }
        return result
    }

    /// Construct an environment merging the bottle values with the given values
    private static func constructWineEnvironment(
        for bottle: Bottle,
        executableURL: URL? = nil,
        environment: [String: String] = [:],
        localWrappers: [String] = [],
        preResolvedBackend: GraphicsBackend? = nil
    ) -> [String: String] {
        WineBottleProvisioning.reconcileUserProfile(bottleURL: bottle.url)
        let resolvedLocale = WineBottleProvisioning.resolveLocale(bottle: bottle, executableURL: executableURL)
        var result: [String: String] = [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "fixme-all",
            "GST_DEBUG": "1",
            "LC_ALL": resolvedLocale,
            "LANG": resolvedLocale,
            "CX_DISABLE_COREAUDIO_MIDI": "1",
            "MTL_DEBUG_LAYER": "0",
            "WINEFSYNC": "0",
            "STEAM_DISABLE_CEF_SANDBOX": "1",
            "CEF_DISABLE_SANDBOX": "1",
            "STEAM_RUNTIME": "0",
            "TZ": TimeZone.current.identifier
        ]
        let effectiveBackend = preResolvedBackend ?? resolveGraphicsBackend(for: bottle, executableURL: executableURL)
        let gptkDeployed = GPTKImporter.isDeployed()
        bottle.settings.environmentVariables(
            wineEnv: &result,
            graphicsBackend: effectiveBackend,
            gptkDeployed: gptkDeployed
        )

        if gptkDeployed {
            let dylib = GPTKImporter.sharedLibrary(inLibraryFolder: WhiskyWineInstaller.libraryFolder)
            result["CX_APPLEGPTK_LIBD3DSHARED_PATH"] = dylib.path(percentEncoded: false)
        }

        if effectiveBackend == .dxmt,
           bottle.settings.metalTrace,
           let exeName = executableURL?.lastPathComponent,
           !exeName.isEmpty {
            let stem = exeName.lowercased().hasSuffix(".exe") ? String(exeName.dropLast(4)) : exeName
            result["DXMT_CAPTURE_EXECUTABLE"] = stem
        }

        result["WINEDLLOVERRIDES"] = WineWinMMBridge.applyingLocalWrappers(
            localWrappers, to: result["WINEDLLOVERRIDES"], explicit: environment["WINEDLLOVERRIDES"]
        )
        guard !environment.isEmpty else { return result }
        let managedOverrides = result["WINEDLLOVERRIDES"]
        result.merge(environment, uniquingKeysWith: { $1 })
        if let customOverrides = environment["WINEDLLOVERRIDES"],
           !customOverrides.isEmpty,
           let managedOverrides,
           customOverrides != managedOverrides {
            result["WINEDLLOVERRIDES"] = "\(managedOverrides);\(customOverrides)"
        }
        return result
    }

    /// Construct an environment merging the bottle values with the given values
    private static func constructWineServerEnvironment(
        for bottle: Bottle, environment: [String: String] = [:]
    ) -> [String: String] {
        var result: [String: String] = [
            "WINEPREFIX": bottle.url.path,
            "WINEDEBUG": "fixme-all",
            "GST_DEBUG": "1",
            "WINEFSYNC": "0"
        ]
        bottle.settings.environmentVariables(wineEnv: &result, graphicsBackend: nil)
        guard !environment.isEmpty else { return result }
        result.merge(environment, uniquingKeysWith: { $1 })
        return result
    }
}

enum WineInterfaceError: LocalizedError {
    case commandFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .commandFailed(let status): return "Wine registry command exited with status \(status)."
        }
    }
}

enum RegistryType: String {
    case dword = "REG_DWORD"
    case string = "REG_SZ"
}

extension Wine {
    public static let logsFolder = FileManager.default.urls(
        for: .libraryDirectory, in: .userDomainMask
    )[0].appending(path: "Logs").appending(path: Bundle.galvadosBundleIdentifier)

    public static func makeFileHandle() throws -> FileHandle {
        if !FileManager.default.fileExists(atPath: Self.logsFolder.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: Self.logsFolder, withIntermediateDirectories: true)
        }

        // Include fractional seconds and a unique suffix so concurrent Wine
        // commands (e.g. ConfigView's parallel registry queries) never collide
        // on the same log file.
        let dateString = Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt).format(Date.now)
        let fileName = "\(dateString)-\(UUID().uuidString.prefix(6))"
        let fileURL = Self.logsFolder.appending(path: fileName).appendingPathExtension("log")
        try Data().write(to: fileURL, options: .atomic)
        return try FileHandle(forWritingTo: fileURL)
    }
}

extension Wine {
    private enum RegistryKey: String {
        case currentVersion = #"HKLM\Software\Microsoft\Windows NT\CurrentVersion"#
        case macDriver = #"HKCU\Software\Wine\Mac Driver"#
        case desktop = #"HKCU\Control Panel\Desktop"#
    }

    private static func addRegistryKey(
        bottle: Bottle, key: String, name: String, data: String, type: RegistryType
    ) async throws {
        let result = try await runWineCommand(
            ["reg", "add", key, "-v", name, "-t", type.rawValue, "-d", data, "-f"], bottle: bottle
        )
        guard result.status == 0 else { throw WineInterfaceError.commandFailed(result.status) }
        let overlayValue: String
        if type == .dword, let intVal = Int(data) {
            overlayValue = "0x" + String(intVal, radix: 16)
        } else {
            overlayValue = data
        }
        setRegistryOverlay(bottleURL: bottle.url, key: key, name: name, entry: .value(overlayValue))
    }

    private static func setRegistryOverlay(bottleURL: URL, key: String, name: String, value: String) {
        setRegistryOverlay(bottleURL: bottleURL, key: key, name: name, entry: .value(value))
    }

    private static func setRegistryOverlay(
        bottleURL: URL, key: String, name: String, entry: RegistryOverlayEntry
    ) {
        let overlayKey = RegistryOverlayKey(
            bottlePath: bottleKey(for: bottleURL),
            key: key.lowercased(),
            name: name.lowercased()
        )
        sessionState.withLock { state in
            state.registryOverlay[overlayKey] = entry
        }
    }

    private static func clearRegistryOverlay(bottleURL: URL) {
        let bottlePath = bottleKey(for: bottleURL)
        sessionState.withLock { state in
            state.registryOverlay = state.registryOverlay.filter { $0.key.bottlePath != bottlePath }
        }
    }

    private static func readLocalRegistryValue(
        bottle: Bottle,
        hiveFile: String,
        fullKey: String,
        section: String,
        name: String,
        type: RegistryType
    ) -> String? {
        let overlayKey = RegistryOverlayKey(
            bottlePath: bottleKey(for: bottle.url),
            key: fullKey.lowercased(),
            name: name.lowercased()
        )
        if let entry = sessionState.withLock({ $0.registryOverlay[overlayKey] }) {
            switch entry {
            case .value(let cached):
                return cached
            case .deleted:
                return nil
            }
        }

        let hiveURL = bottle.url.appending(path: hiveFile)
        guard let content = try? String(contentsOf: hiveURL, encoding: .utf8) else {
            return nil
        }

        let escapedSection = section.replacingOccurrences(of: "\\", with: "\\\\")
        let targetHeader = "[\(escapedSection)]".lowercased()
        let quotedName = "\"\(name)\"=".lowercased()

        var inSection = false
        for rawLine in content.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                if inSection {
                    return nil
                }
                let lower = line.lowercased()
                if lower == targetHeader || lower.hasPrefix(targetHeader + " ") {
                    inSection = true
                }
                continue
            }
            guard inSection, line.lowercased().hasPrefix(quotedName) else { continue }
            let rawValue = String(line.dropFirst(quotedName.count))
            switch type {
            case .string:
                if rawValue.hasPrefix("\""), rawValue.hasSuffix("\""), rawValue.count >= 2 {
                    return String(rawValue.dropFirst().dropLast())
                }
                return rawValue
            case .dword:
                let lower = rawValue.lowercased()
                if lower.hasPrefix("dword:") {
                    return "0x" + String(lower.dropFirst("dword:".count))
                }
                return rawValue
            }
        }
        return nil
    }

    private static func queryRegistryKey(
        bottle: Bottle, key: String, name: String, type: RegistryType
    ) async throws -> String? {
        let output = try await runWine(["reg", "query", key, "-v", name], bottle: bottle)
        let lines = output.split(omittingEmptySubsequences: true, whereSeparator: \.isNewline)

        guard let line = lines.first(where: { $0.contains(type.rawValue) }) else { return nil }
        let array = line.split(omittingEmptySubsequences: true, whereSeparator: \.isWhitespace)
        guard let value = array.last else { return nil }
        return String(value)
    }

    public static func changeBuildVersion(bottle: Bottle, version: Int) async throws {
        try await addRegistryKey(bottle: bottle, key: RegistryKey.currentVersion.rawValue,
                                name: "CurrentBuild", data: "\(version)", type: .string)
        try await addRegistryKey(bottle: bottle, key: RegistryKey.currentVersion.rawValue,
                                name: "CurrentBuildNumber", data: "\(version)", type: .string)
    }

    public static func buildVersion(bottle: Bottle) async throws -> String? {
        let hiveURL = bottle.url.appending(path: "system.reg")
        if FileManager.default.fileExists(atPath: hiveURL.path(percentEncoded: false)) {
            return readLocalRegistryValue(
                bottle: bottle,
                hiveFile: "system.reg",
                fullKey: RegistryKey.currentVersion.rawValue,
                section: #"Software\Microsoft\Windows NT\CurrentVersion"#,
                name: "CurrentBuild",
                type: .string
            )
        }
        return try await Wine.queryRegistryKey(
            bottle: bottle, key: RegistryKey.currentVersion.rawValue,
            name: "CurrentBuild", type: .string
        )
    }

    /// 按 Wine winemac.drv 规则解析 RetinaMode 注册表字符串（兼容 y/Y/yes/t/true/1）
    static func parseRetinaModeRegistryValue(_ raw: String?) -> Bool {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              let first = trimmed.first?.lowercased() else {
            return false
        }
        return first == "y" || first == "t" || first == "1"
    }

    public static func retinaMode(bottle: Bottle) async throws -> Bool {
        let hiveURL = bottle.url.appending(path: "user.reg")
        let output: String?
        if FileManager.default.fileExists(atPath: hiveURL.path(percentEncoded: false)) {
            output = readLocalRegistryValue(
                bottle: bottle,
                hiveFile: "user.reg",
                fullKey: RegistryKey.macDriver.rawValue,
                section: #"Software\Wine\Mac Driver"#,
                name: "RetinaMode",
                type: .string
            )
        } else {
            output = try await Wine.queryRegistryKey(
                bottle: bottle, key: RegistryKey.macDriver.rawValue, name: "RetinaMode", type: .string
            )
        }
        return parseRetinaModeRegistryValue(output)
    }

    public static func changeRetinaMode(bottle: Bottle, retinaMode: Bool) async throws {
        try await Wine.addRegistryKey(
            bottle: bottle, key: RegistryKey.macDriver.rawValue, name: "RetinaMode", data: retinaMode ? "y" : "n",
            type: .string
        )
        let key = bottleKey(for: bottle.url)
        let hasActive = sessionState.withLock { state -> Bool in
            state.dirtyRetinaBottles.insert(key)
            return (state.activeProgramCounts[key] ?? 0) > 0
        }
        // 容器空闲时立即重启常驻 wineserver 并重新预热，确保下次启动读取最新 RetinaMode
        if !hasActive {
            await restartServer(bottle: bottle)
            prewarmBottle(bottle)
        }
    }

    public static func dpiResolution(bottle: Bottle) async throws -> Int? {
        let hiveURL = bottle.url.appending(path: "user.reg")
        let output: String?
        if FileManager.default.fileExists(atPath: hiveURL.path(percentEncoded: false)) {
            output = readLocalRegistryValue(
                bottle: bottle,
                hiveFile: "user.reg",
                fullKey: RegistryKey.desktop.rawValue,
                section: #"Control Panel\Desktop"#,
                name: "LogPixels",
                type: .dword
            )
        } else {
            output = try await Wine.queryRegistryKey(
                bottle: bottle, key: RegistryKey.desktop.rawValue, name: "LogPixels", type: .dword
            )
        }
        guard let output else { return nil }

        let noPrefix = output.replacingOccurrences(of: "0x", with: "")
        let int = Int(noPrefix, radix: 16)
        guard let int = int else { return nil }
        if int == 0 {
            // Repair bottles where LogPixels was previously written as 0.
            try? await changeDpiResolution(bottle: bottle, dpi: 96)
            return 96
        }
        return int
    }

    public static func changeDpiResolution(bottle: Bottle, dpi: Int) async throws {
        try await Wine.addRegistryKey(
            bottle: bottle, key: RegistryKey.desktop.rawValue, name: "LogPixels", data: String(dpi),
            type: .dword
        )
    }

    @discardableResult
    public static func control(bottle: Bottle) async throws -> String {
        return try await Wine.runWine(["control"], bottle: bottle)
    }

    @discardableResult
    public static func regedit(bottle: Bottle) async throws -> String {
        return try await Wine.runWine(["regedit"], bottle: bottle)
    }

    @discardableResult
    public static func cfg(bottle: Bottle) async throws -> String {
        return try await Wine.runWine(["winecfg"], bottle: bottle)
    }

    @discardableResult
    public static func changeWinVersion(bottle: Bottle, win: WinVersion) async throws -> String {
        clearRegistryOverlay(bottleURL: bottle.url)
        let output = try await Wine.runWine(["winecfg", "-v", win.rawValue], bottle: bottle)
        if let build = try? await Wine.queryRegistryKey(
            bottle: bottle, key: RegistryKey.currentVersion.rawValue,
            name: "CurrentBuild", type: .string
        ) {
            setRegistryOverlay(
                bottleURL: bottle.url,
                key: RegistryKey.currentVersion.rawValue,
                name: "CurrentBuild",
                value: build
            )
        }
        return output
    }
}

// swiftlint:enable file_length type_body_length
