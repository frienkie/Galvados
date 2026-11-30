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

    public var errorDescription: String? {
        switch self {
        case let .syncBootstrapFailed(detail):
            return detail.isEmpty ? "Wine synchronization initialization failed." : detail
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

    private struct RegistryOverlayKey: Hashable, Sendable {
        let bottlePath: String
        let key: String
        let name: String
    }

    private struct SessionState: Sendable {
        var prewarmingPaths: Set<String> = []
        var prewarmedSyncModes: [String: EnhancedSync] = [:]
        var prewarmServerEnvs: [String: [String: String]] = [:]
        var activeProgramCounts: [String: Int] = [:]
        var preparedBackends: [String: PreparedBackendKey] = [:]
        var registryOverlay: [RegistryOverlayKey: String] = [:]
    }

    private static let sessionState = OSAllocatedUnfairLock(initialState: SessionState())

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

    /// Run a `wine` process with the given arguments and environment variables returning a stream of output
    public static func runWineProcess(
        name: String? = nil, args: [String], bottle: Bottle, environment: [String: String] = [:],
        directory: URL? = nil, executableURL: URL? = nil, interactive: Bool = false,
        enhancedCompatibilityMode: Bool = false
    ) throws -> AsyncStream<ProcessOutput> {
        let wrapperLease = try executableURL.map { try wrapperLaunchLease(for: $0) }
        let launchEnvironment = prepareProgramEnvironment(
            for: bottle, executableURL: executableURL, environment: environment,
            enhancedCompatibilityMode: enhancedCompatibilityMode
        )
        return try runPreparedWineProcess(
            name: name, args: args, bottle: bottle, environment: launchEnvironment,
            directory: directory, interactive: interactive, wrapperLease: wrapperLease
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
        // Read the current opt-ins for every launch, including existing shortcuts.
        let compatibility = ProgramCompatibilitySettings.load(for: url, in: bottle.url)
        let useEnhancedCompatibility = compatibility.isEnabled
        await WineBottleProvisioning.ensureBottleProvisioned(bottle: bottle)
        timings.mark("provisioning")
        let resolvedBackend = resolveGraphicsBackend(for: bottle, executableURL: url)
        try prepareGraphicsBackend(for: bottle, executableURL: url)
        if resolvedBackend == .d3dMetal, shouldSteerToDXVK(executableURL: url) {
            try? await writeSteeredDXVKAppDefaults(for: url, bottle: bottle)
        }
        timings.mark("graphics")

        ensurePersistentServer(for: bottle)
        timings.mark("wineserver")
        WineAudioActivityTracker.shared.beginProgramSession()
        beginActiveProgram(for: bottle.url)
        defer { endActiveProgram(for: bottle.url) }
        let sharedSaves = beginSharedSaveSession(for: bottle, environment: environment)
        defer { sharedSaves?.finish() }
        timings.mark("sharedSaves")
        if (environment["WINEPREFIX"] ?? bottle.url.path) == bottle.url.path {
            await applyDisplayModeset(for: url, bottle: bottle, enabled: compatibility.emulateModeset == true)
        }
        timings.mark("displayCompatibility")
        let wrapperLease = try wrapperLaunchLease(for: url)
        let launchEnvironment = prepareProgramEnvironment(
            for: bottle, executableURL: url, environment: environment,
            enhancedCompatibilityMode: useEnhancedCompatibility
        )
        timings.mark("environmentAndWinMM")

        let launchArgs: [String]
        if url.pathExtension.lowercased() == "exe" {
            launchArgs = [url.path(percentEncoded: false)] + args
        } else {
            launchArgs = ["start", "/wait", "/unix", url.path(percentEncoded: false)] + args
        }

        let launchTimings = timings.summary(backend: resolvedBackend, enhancedCompatibility: useEnhancedCompatibility)
        @Sendable func executeOnce(attempt: Int) async throws -> (status: Int32, syncFailed: Bool, syncDetail: String) {
            var syncFailed = false
            var syncDetail = ""
            var status: Int32 = 0

            for await output in try Self.runPreparedWineProcess(
                name: url.lastPathComponent, args: launchArgs, bottle: bottle, environment: launchEnvironment,
                directory: url.deletingLastPathComponent(), interactive: true,
                launchTimings: "\(launchTimings), attempt=\(attempt)", wrapperLease: wrapperLease
            ) {
                switch output {
                case let .error(line), let .message(line):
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
                case .started:
                    break
                }
            }
            return (status, syncFailed, syncDetail)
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

    /// Pre-warms `wineserver -p` and core Wine background services for a bottle
    /// without blocking the caller or emitting launch logs.
    public static func prewarmBottle(_ bottle: Bottle) {
        guard WhiskyWineInstaller.isWhiskyWineInstalled(),
              bottle.isAvailable,
              !bottle.inFlight else {
            return
        }
        let key = bottleKey(for: bottle.url)
        let desiredMode = bottle.settings.enhancedSync
        let shouldStart = sessionState.withLock { state -> Bool in
            guard !state.prewarmingPaths.contains(key),
                  state.prewarmedSyncModes[key] != desiredMode else {
                return false
            }
            state.prewarmingPaths.insert(key)
            return true
        }
        guard shouldStart else { return }

        Task.detached(priority: .utility) {
            await WineBottleProvisioning.ensureBottleProvisioned(bottle: bottle)
            try? prepareGraphicsBackend(for: bottle)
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
            let serverEnv = constructWineServerEnvironment(for: bottle)
            sessionState.withLock { state in
                state.prewarmingPaths.remove(key)
                if didComplete {
                    state.prewarmedSyncModes[key] = desiredMode
                    state.prewarmServerEnvs[key] = serverEnv
                } else {
                    state.prewarmedSyncModes.removeValue(forKey: key)
                    state.prewarmServerEnvs.removeValue(forKey: key)
                }
            }
        }
    }

    /// Terminates persistent `wineserver` daemons for bottles that no longer
    /// have any active programs running under Whisky.
    public static func shutdownIdlePrewarmedServers() {
        let idleServers = sessionState.withLock { state -> [(path: String, env: [String: String]?)] in
            let idlePaths = state.prewarmedSyncModes.keys.filter { (state.activeProgramCounts[$0] ?? 0) == 0 }
            var items: [(path: String, env: [String: String]?)] = []
            for path in idlePaths {
                items.append((path, state.prewarmServerEnvs[path]))
                state.prewarmedSyncModes.removeValue(forKey: path)
                state.prewarmServerEnvs.removeValue(forKey: path)
            }
            return items
        }
        guard FileManager.default.isExecutableFile(atPath: wineserverBinary.path(percentEncoded: false)) else {
            return
        }
        for item in idleServers {
            let process = Process()
            process.executableURL = wineserverBinary
            process.arguments = ["-k"]
            process.environment = item.env ?? [
                "WINEPREFIX": item.path,
                "WINEDEBUG": "fixme-all",
                "GST_DEBUG": "1"
            ]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            try? process.run()
            process.waitUntilExit()
        }
    }

    private static func forceResetServerSynchronously(for bottle: Bottle) {
        let key = bottleKey(for: bottle.url)
        sessionState.withLock { state in
            state.prewarmedSyncModes.removeValue(forKey: key)
            state.prewarmServerEnvs.removeValue(forKey: key)
            state.preparedBackends.removeValue(forKey: key)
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
        let key = bottleKey(for: bottle.url)
        let desiredMode = bottle.settings.enhancedSync
        let currentMode = sessionState.withLock { $0.prewarmedSyncModes[key] }
        guard currentMode != desiredMode,
              FileManager.default.isExecutableFile(atPath: wineserverBinary.path(percentEncoded: false)) else {
            return
        }
        if currentMode != nil {
            forceResetServerSynchronously(for: bottle)
        }
        let serverEnv = constructWineServerEnvironment(for: bottle)
        let process = Process()
        process.executableURL = wineserverBinary
        process.arguments = ["-p"]
        process.environment = serverEnv
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        process.qualityOfService = .userInitiated
        do {
            try process.run()
            process.waitUntilExit()
            if markReady && process.terminationStatus == 0 {
                sessionState.withLock { state in
                    state.prewarmedSyncModes[key] = desiredMode
                    state.prewarmServerEnvs[key] = serverEnv
                }
            }
        } catch {
            Logger.wineKit.debug("Failed to start persistent wineserver: \(error.localizedDescription)")
        }
    }

    private static func beginActiveProgram(for bottleURL: URL) {
        let key = bottleKey(for: bottleURL)
        sessionState.withLock { state in
            state.activeProgramCounts[key, default: 0] += 1
        }
    }

    private static func endActiveProgram(for bottleURL: URL) {
        let key = bottleKey(for: bottleURL)
        let totalRemaining = sessionState.withLock { state -> Int in
            let next = max(0, (state.activeProgramCounts[key] ?? 0) - 1)
            if next == 0 {
                state.activeProgramCounts.removeValue(forKey: key)
            } else {
                state.activeProgramCounts[key] = next
            }
            return state.activeProgramCounts.values.reduce(0, +)
        }
        if totalRemaining == 0 {
            WineAudioActivityTracker.shared.endAll()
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

        let env = constructWineEnvironment(for: bottle, environment: constructWineEnvironment(for: bottle))
        for environment in env {
            cmd += "\nexport \(environment.key)=\"\(environment.value)\""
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
        try await runWine(args, bottle: bottle, environment: environment, executableURL: nil)
    }

    private static func runWine(
        _ args: [String], bottle: Bottle?, environment: [String: String], executableURL: URL?,
        enhancedCompatibilityMode: Bool = false
    ) async throws -> String {
        try await runWineCommand(
            args, bottle: bottle, environment: environment, executableURL: executableURL,
            enhancedCompatibilityMode: enhancedCompatibilityMode
        ).output
    }

    private static func runWineCommand(
        _ args: [String], bottle: Bottle?, environment: [String: String] = [:], executableURL: URL? = nil,
        enhancedCompatibilityMode: Bool = false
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
                enhancedCompatibilityMode: enhancedCompatibilityMode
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
        await WineBottleProvisioning.ensureBottleProvisioned(bottle: bottle)
        try prepareGraphicsBackend(for: bottle, executableURL: url)
        WineAudioActivityTracker.shared.beginProgramSession()
        beginActiveProgram(for: bottle.url)
        defer { endActiveProgram(for: bottle.url) }
        let sharedSaves = beginSharedSaveSession(for: bottle, environment: [:])
        defer { sharedSaves?.finish() }
        return try await runWineCommand(
            ["cmd", "/c", url.path(percentEncoded: false)], bottle: bottle, executableURL: url,
            enhancedCompatibilityMode: ProgramCompatibilitySettings.isEnabled(for: url, in: bottle.url)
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
        sessionState.withLock { state in
            state.prewarmedSyncModes.removeValue(forKey: key)
            state.prewarmServerEnvs.removeValue(forKey: key)
            state.prewarmingPaths.remove(key)
            state.activeProgramCounts.removeValue(forKey: key)
            state.preparedBackends.removeValue(forKey: key)
        }
        WineAudioActivityTracker.shared.endAll()
        Task.detached(priority: .userInitiated) {
            do {
                _ = try await runWineserver(["-k"], bottle: bottle)
            } catch {
                Logger.wineKit.error("Failed to kill bottle: \(error)")
            }
        }
    }

    static func restartServer(bottle: Bottle) async {
        let key = bottleKey(for: bottle.url)
        sessionState.withLock { state in
            state.prewarmedSyncModes.removeValue(forKey: key)
            state.prewarmServerEnvs.removeValue(forKey: key)
            state.preparedBackends.removeValue(forKey: key)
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
              let existing = try? Data(contentsOf: deployed),
              let source = try? Data(contentsOf: original),
              existing.count == source.count,
              existing.count >= 0x50
        else { return false }
        let window = 0x40 ..< 0x50
        return existing[..<window.lowerBound] == source[..<window.lowerBound]
            && existing[window.upperBound...] == source[window.upperBound...]
    }

    /// Chromium / CEF / Electron front-ends fail swapchain creation under DXMT/D3DMetal and require DXVK.
    private static func shouldSteerToDXVK(executableURL: URL?) -> Bool {
        guard let executableURL else { return false }
        let dxvkD3D11 = dxvkFolder.appending(path: "x64").appending(path: "d3d11.dll")
        guard FileManager.default.fileExists(atPath: dxvkD3D11.path(percentEncoded: false)) else { return false }

        let name = executableURL.lastPathComponent.lowercased()
        let steeredLaunchers: Set<String> = [
            "steam.exe", "epicgameslauncher.exe", "eadesktop.exe",
            "battle.net.exe", "galaxyclient.exe", "upc.exe"
        ]
        if steeredLaunchers.contains(name) {
            return true
        }
        let dir = executableURL.deletingLastPathComponent()
        let cefDLL = dir.appending(path: "libcef.dll").path(percentEncoded: false)
        let electronAsar = dir.appending(path: "resources").appending(path: "app.asar").path(percentEncoded: false)
        return FileManager.default.fileExists(atPath: cefDLL) || FileManager.default.fileExists(atPath: electronAsar)
    }

    public static func resolveGraphicsBackend(for bottle: Bottle, executableURL: URL? = nil) -> GraphicsBackend {
        switch bottle.settings.graphicsBackend {
        case .d3dMetal:
            if WhiskyWineInstaller.isD3DMetalInstalled() {
                return .d3dMetal
            }
            if shouldSteerToDXVK(executableURL: executableURL) {
                return .dxvk
            }
            return isDXMTAvailable() ? .dxmt : .dxvk
        case .dxmt:
            if shouldSteerToDXVK(executableURL: executableURL) {
                return .dxvk
            }
            return isDXMTAvailable() ? .dxmt : .dxvk
        case .dxvk:
            return .dxvk
        case .wined3d:
            return .wined3d
        }
    }

    public static func prepareGraphicsBackend(for bottle: Bottle, executableURL: URL? = nil) throws {
        let resolved = resolveGraphicsBackend(for: bottle, executableURL: executableURL)
        let steered = (resolved == .d3dMetal && shouldSteerToDXVK(executableURL: executableURL))
        let key = bottleKey(for: bottle.url)
        let targetState = PreparedBackendKey(backend: resolved, metalFX: bottle.settings.metalFX)
        let system32D3D11 = bottle.url.appending(path: "drive_c").appending(path: "windows")
            .appending(path: "system32").appending(path: "d3d11.dll")

        if !steered,
           sessionState.withLock({ $0.preparedBackends[key] == targetState }),
           FileManager.default.fileExists(atPath: system32D3D11.path(percentEncoded: false)) {
            return
        }

        switch resolved {
        case .d3dMetal:
            if steered {
                try enableDXVK(bottle: bottle)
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

    public static func enableDXVK(bottle: Bottle) throws {
        let windowsDir = bottle.url.appending(path: "drive_c").appending(path: "windows")
        let system32 = windowsDir.appending(path: "system32")
        let syswow64 = windowsDir.appending(path: "syswow64")

        try FileManager.default.replaceDLLs(
            in: system32,
            withContentsIn: Wine.dxvkFolder.appending(path: "x64")
        )
        reconcileDXGIForDXVK(prefixRoot: bottle.url)

        if FileManager.default.fileExists(atPath: syswow64.path(percentEncoded: false)) {
            try FileManager.default.replaceDLLs(
                in: syswow64,
                withContentsIn: Wine.dxvkFolder.appending(path: "x32")
            )
        }
        if bottle.settings.graphicsBackend != .d3dMetal {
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
        for dll in dlls {
            restoreBuiltinDLLIfNative(
                dll, in: system32, arch: "x86_64-windows",
                createIfMissing: ensurePlaceholdersExist
            )
            if FileManager.default.fileExists(atPath: syswow64.path(percentEncoded: false)) {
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
            try Data().write(to: receipt, options: .atomic)
            try await addRegistryKey(bottle: bottle, key: key, name: value, data: managed, type: .string)
        } else {
            if result.status == 0, result.output.split(whereSeparator: \.isNewline).contains(where: { line in
                line.split(whereSeparator: \.isWhitespace).map(String.init) == [value, "REG_SZ", managed]
            }) {
                let deletion = try await runWineCommand(["reg", "delete", key, "-v", value, "-f"], bottle: bottle)
                guard deletion.status == 0 else { throw WineInterfaceError.commandFailed(deletion.status) }
                let overlayKey = RegistryOverlayKey(
                    bottlePath: bottleKey(for: bottle.url), key: key.lowercased(), name: value.lowercased()
                )
                sessionState.withLock { _ = $0.registryOverlay.removeValue(forKey: overlayKey) }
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
        _ = try await runWine(["reg", "import", regURL.path(percentEncoded: false)], bottle: bottle)
    }

    private static func wrapperLaunchLease(for executable: URL) throws -> SharedSaveFileLock {
        try WineLegacyWrapperInstaller.directoryLock(for: executable.deletingLastPathComponent(), mode: .shared)
    }

    /// Apply detected graphics wrappers and prepare the per-launch WinMM override.
    private static func prepareProgramEnvironment(
        for bottle: Bottle, executableURL: URL?, environment: [String: String],
        enhancedCompatibilityMode: Bool = false
    ) -> [String: String] {
        let useLocalWrappers = enhancedCompatibilityMode && (environment["WINEPREFIX"] ?? bottle.url.path) == bottle.url.path
        let wrappers = if useLocalWrappers, let executableURL {
            (try? WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executableURL)) ?? []
        } else {
            [String]()
        }
        var result = constructWineEnvironment(
            for: bottle, executableURL: executableURL, environment: environment, localWrappers: wrappers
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
        for bottle: Bottle, executableURL: URL? = nil, environment: [String: String] = [:], localWrappers: [String] = []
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
        bottle.settings.environmentVariables(wineEnv: &result)

        let gptkDeployed = GPTKImporter.isDeployed()
        if gptkDeployed {
            let dylib = GPTKImporter.sharedLibrary(inLibraryFolder: WhiskyWineInstaller.libraryFolder)
            result["CX_APPLEGPTK_LIBD3DSHARED_PATH"] = dylib.path(percentEncoded: false)
        }

        let effectiveBackend = resolveGraphicsBackend(for: bottle, executableURL: executableURL)
        switch effectiveBackend {
        case .d3dMetal:
            result.removeValue(forKey: "WINEDLLOVERRIDES")
        case .dxmt:
            result["WINEDLLOVERRIDES"] = gptkDeployed
                ? "d3d10core=n,b;d3d11=n,b;d3d12=;dxgi=n,b;winemetal=b"
                : "d3d10core=n,b;d3d11=n,b;dxgi=n,b;winemetal=b"
            if bottle.settings.metalTrace, let exeName = executableURL?.lastPathComponent, !exeName.isEmpty {
                let stem = exeName.lowercased().hasSuffix(".exe") ? String(exeName.dropLast(4)) : exeName
                result["DXMT_CAPTURE_EXECUTABLE"] = stem
            }
        case .dxvk:
            result["WINEDLLOVERRIDES"] = gptkDeployed
                ? "d3d10core=n,b;d3d11=n,b;d3d12=;d3d9=n,b;dxgi=n,b"
                : "d3d10core=n,b;d3d11=n,b;d3d9=n,b;dxgi=n,b"
            result["MVK_CONFIG_SHOULD_MAXIMIZE_CONCURRENT_COMPILATION"] = "1"
            if bottle.settings.dxvkAsync {
                result["DXVK_ASYNC"] = "1"
            }
        case .wined3d:
            result["WINEDLLOVERRIDES"] = "d3d10core=b;d3d11=b;d3d9=b;dxgi=b"
            result["WINED3DMETAL"] = "0"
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
        bottle.settings.environmentVariables(wineEnv: &result)
        result.removeValue(forKey: "WINEDLLOVERRIDES")
        guard !environment.isEmpty else { return result }
        result.merge(environment, uniquingKeysWith: { $1 })
        return result
    }
}

enum WineInterfaceError: LocalizedError {
    case invalidResponce
    case commandFailed(Int32)

    var errorDescription: String? {
        switch self {
        case .invalidResponce: return nil
        case .commandFailed(let status): return "Wine registry command exited with status \(status)."
        }
    }
}

enum RegistryType: String {
    case binary = "REG_BINARY"
    case dword = "REG_DWORD"
    case qword = "REG_QWORD"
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
        setRegistryOverlay(bottleURL: bottle.url, key: key, name: name, value: overlayValue)
    }

    private static func setRegistryOverlay(bottleURL: URL, key: String, name: String, value: String) {
        let overlayKey = RegistryOverlayKey(
            bottlePath: bottleKey(for: bottleURL),
            key: key.lowercased(),
            name: name.lowercased()
        )
        sessionState.withLock { state in
            state.registryOverlay[overlayKey] = value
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
        if let cached = sessionState.withLock({ $0.registryOverlay[overlayKey] }) {
            return cached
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
            case .binary, .qword:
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

    public static func winVersion(bottle: Bottle) async throws -> WinVersion {
        let output = try await Wine.runWine(["winecfg", "-v"], bottle: bottle)
        let lines = output.split(whereSeparator: \.isNewline)

        if let lastLine = lines.last {
            let winString = String(lastLine)

            if let version = WinVersion(rawValue: winString) {
                return version
            }
        }

        throw WineInterfaceError.invalidResponce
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

    public static func retinaMode(bottle: Bottle) async throws -> Bool {
        let values: Set<String> = ["y", "n"]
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
        guard let output, values.contains(output) else {
            return false
        }
        return output == "y"
    }

    public static func changeRetinaMode(bottle: Bottle, retinaMode: Bool) async throws {
        try await Wine.addRegistryKey(
            bottle: bottle, key: RegistryKey.macDriver.rawValue, name: "RetinaMode", data: retinaMode ? "y" : "n",
            type: .string
        )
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
