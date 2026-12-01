//
//  BottleVM.swift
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
import os.log
import SemanticVersion
import GalvadosKit

private let bottleVMLogger = Logger(subsystem: Bundle.galvadosBundleIdentifier, category: "BottleVM")

// MARK: - Bottle Creation Errors

enum BottleCreationError: LocalizedError, Equatable {
    case directoryCreationFailed
    case metadataCreationFailed
    case wineVersionChangeFailed
    case persistenceSaveFailed
    /// The Wine runtime (WhiskyWine) is not installed, so the prefix can't be
    /// initialized. Surfaced with a "Run Setup" action in the failure alert.
    case runtimeMissing
    /// The chosen location failed pre-flight validation. Carries the already
    /// localized, user-facing message (built at the throw site) since the alert
    /// displays `errorDescription` verbatim.
    case locationUnsuitable(message: String)

    var errorDescription: String? {
        switch self {
        case .directoryCreationFailed:
            return String(localized: "bottle.creation.error.directoryCreationFailed")
        case .metadataCreationFailed:
            return String(localized: "bottle.creation.error.metadataCreationFailed")
        case .wineVersionChangeFailed:
            return String(localized: "bottle.creation.error.wineVersionChangeFailed")
        case .persistenceSaveFailed:
            return String(localized: "bottle.creation.error.persistenceSaveFailed")
        case .runtimeMissing:
            return String(localized: "bottle.creation.error.runtimeMissing")
        case let .locationUnsuitable(message):
            return message
        }
    }
}

// swiftlint:disable:next todo
// TODO: Don't use unchecked!
final class BottleVM: ObservableObject, @unchecked Sendable {
    @MainActor static let shared = BottleVM()

    var bottlesList = BottleData()
    @Published var bottles: [Bottle] = []

    /// Set when a bottle creation attempt fails, so `ContentView` can present a
    /// failure alert with copyable diagnostics instead of the bottle silently
    /// vanishing from the sidebar.
    @Published var bottleCreationAlert: BottleCreationAlert?

    struct BottleCreationAlert: Identifiable {
        let id = UUID()
        let message: String
        let diagnostics: String
        /// When true the alert offers a "Run Setup" action so the user can
        /// install the missing Wine runtime directly.
        let isRuntimeMissing: Bool
    }

    @MainActor
    func loadBottles() {
        let previousBottles = bottles
        bottles = bottlesList.loadBottles()
        // 清理旧容器对 Program 的强引用数组，打破 Bottle <-> Program 引用环便于释放内存
        for oldBottle in previousBottles {
            oldBottle.programs.removeAll()
        }
    }

    func countActive() -> Int {
        return bottles.filter { $0.isAvailable == true }.count
    }

    func createNewBottle(bottleName: String, winVersion: WinVersion, bottleURL: URL) -> URL {
        let newBottleDir = bottleURL.appending(path: UUID().uuidString)

        let request = BottleCreationRequest(
            bottleName: bottleName,
            winVersion: winVersion,
            bottleURL: bottleURL,
            newBottleDir: newBottleDir
        )
        Task.detached {
            await self.createBottleTask(request: request)
        }
        return newBottleDir
    }

    private struct BottleCreationRequest: Sendable {
        let bottleName: String
        let winVersion: WinVersion
        let bottleURL: URL
        let newBottleDir: URL
    }

    private func createBottleTask(request: BottleCreationRequest) async {
        var bottle: Bottle?
        do {
            try validateCreationPrerequisites(request: request)

            let createdBottle = Bottle(bottleUrl: request.newBottleDir, inFlight: true)
            bottle = createdBottle
            await MainActor.run {
                self.bottles.append(createdBottle)
            }

            try await configureBottle(createdBottle, request: request)
            await MainActor.run {
                createdBottle.inFlight = false
                createdBottle.isAvailable = true
            }
            try await registerBottle(request: request)
        } catch {
            await handleBottleCreationFailure(error, request: request, bottle: bottle)
        }
    }

    /// Fails fast, before anything is created, when the runtime is missing or
    /// the chosen location can't hold a bottle.
    private func validateCreationPrerequisites(request: BottleCreationRequest) throws {
        // The Wine runtime is required to initialize the prefix; fail fast with
        // an actionable error instead of a low-level file-not-found failure
        // from the wine invocation.
        guard WhiskyWineInstaller.isWhiskyWineInstalled() else {
            throw BottleCreationError.runtimeMissing
        }

        // Pre-flight the chosen location before creating anything, so an
        // unwritable or near-full destination surfaces a clear error up front
        // instead of a cryptic late wineboot failure.
        if let locationError = preflightError(for: request.bottleURL) {
            throw locationError
        }

        try createBottleDirectory(at: request.newBottleDir)
    }

    private func createBottleDirectory(at url: URL) throws {
        let fileManager = FileManager.default
        try fileManager.createDirectory(at: url, withIntermediateDirectories: true, attributes: nil)
        guard fileManager.fileExists(atPath: url.path(percentEncoded: false)) else {
            throw BottleCreationError.directoryCreationFailed
        }
    }

    private func preflightError(for bottleURL: URL) -> BottleCreationError? {
        switch BottleLocationValidation.validate(at: bottleURL) {
        case .valid:
            return nil
        case let .notWritable(path):
            return .locationUnsuitable(
                message: String(format: String(localized: "bottle.creation.preflight.notWritable"), path)
            )
        case let .insufficientSpace(availableBytes, requiredBytes):
            return .locationUnsuitable(
                message: String(
                    format: String(localized: "bottle.creation.preflight.insufficientSpace"),
                    ByteCountFormatter.string(fromByteCount: availableBytes, countStyle: .file),
                    ByteCountFormatter.string(fromByteCount: requiredBytes, countStyle: .file)
                )
            )
        }
    }

    private func configureBottle(_ bottle: Bottle, request: BottleCreationRequest) async throws {
        await MainActor.run {
            bottle.settings.windowsVersion = request.winVersion
            bottle.settings.name = request.bottleName
        }

        do {
            try await Wine.changeWinVersion(bottle: bottle, win: request.winVersion)
        } catch {
            throw BottleCreationError.wineVersionChangeFailed
        }
        let wineVer = try await Wine.wineVersion()
        let parsedWineVersion = Self.parseWineVersion(wineVer)
        await MainActor.run {
            bottle.settings.wineVersion = parsedWineVersion
        }
        await WineBottleProvisioning.ensureBottleProvisioned(bottle: bottle)
    }

    /// Parses Wine version strings such as `"7.7"` or `"7.7.0"` into a `SemanticVersion`.
    private static func parseWineVersion(_ versionString: String) -> SemanticVersion {
        if let exact = SemanticVersion(versionString) {
            return exact
        }
        let parts = versionString.split(separator: ".").compactMap { Int($0) }
        if parts.count == 2 {
            return SemanticVersion(parts[0], parts[1], 0)
        }
        return SemanticVersion(0, 0, 0)
    }

    /// Persists the new bottle through `registerBottlePath`, which verifies the
    /// entries file on disk actually contains it. A silent save failure here
    /// used to make the bottle vanish on the next launch with no explanation.
    private func registerBottle(request: BottleCreationRequest) async throws {
        let persisted = await MainActor.run {
            self.bottlesList.registerBottlePath(request.newBottleDir)
        }
        guard persisted else {
            throw BottleCreationError.persistenceSaveFailed
        }
        await MainActor.run {
            self.loadBottles()
        }
    }

    /// Cleans up a failed creation attempt and raises the failure alert, so the
    /// user always learns why a bottle didn't stick around.
    private func handleBottleCreationFailure(
        _ error: Error,
        request: BottleCreationRequest,
        bottle: Bottle?
    ) async {
        let message = error.localizedDescription
        let diagnostics = makeBottleCreationDiagnostics(request: request, error: error)
        bottleVMLogger.error("Failed to create new bottle: \(message)")
        bottleVMLogger.error("\(diagnostics, privacy: .public)")

        await MainActor.run {
            // Drop the placeholder entry so the sidebar doesn't keep a
            // half-created bottle around.
            if let bottle, let index = self.bottles.firstIndex(of: bottle) {
                self.bottles.remove(at: index)
            }
            // If the failed attempt managed to register the path before the
            // save was found to be unreliable, undo it so the registry doesn't
            // keep pointing at the directory we're about to delete.
            if let index = self.bottlesList.paths.firstIndex(of: request.newBottleDir) {
                self.bottlesList.paths.remove(at: index)
            }
            self.bottleCreationAlert = BottleCreationAlert(
                message: message,
                diagnostics: diagnostics,
                isRuntimeMissing: (error as? BottleCreationError) == .runtimeMissing
            )
        }

        // Remove the half-created directory so a retry starts from a clean slate.
        try? FileManager.default.removeItem(at: request.newBottleDir)
    }
}

// MARK: - Diagnostics

extension BottleVM {
    private func makeBottleCreationDiagnostics(
        request: BottleCreationRequest,
        error: Error
    ) -> String {
        var lines: [String] = []
        lines.append("Whisky Bottle Creation Diagnostics")
        lines.append("Timestamp: \(Date().formatted())")
        lines.append("")
        appendInputDiagnostics(into: &lines, request: request)
        appendSystemDiagnostics(into: &lines)
        appendFilesystemDiagnostics(into: &lines, request: request)
        appendErrorDiagnostics(into: &lines, error: error)

        // Keep diagnostics bounded for copy/paste.
        return String(lines.joined(separator: "\n").prefix(4_000))
    }

    private func appendInputDiagnostics(into lines: inout [String], request: BottleCreationRequest) {
        lines.append("[INPUT]")
        lines.append("Bottle Name: \(request.bottleName)")
        lines.append("Windows Version: \(request.winVersion.rawValue)")
        lines.append("Target Folder: \(redactHome(request.bottleURL))")
        lines.append("New Bottle Dir: \(redactHome(request.newBottleDir))")
        lines.append("")
    }

    private func appendSystemDiagnostics(into lines: inout [String]) {
        let systemVersion = ProcessInfo.processInfo.operatingSystemVersion
        let whiskyVersion = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "unknown"
        let buildNumber = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? ""

        lines.append("[SYSTEM]")
        lines.append(
            "macOS Version: \(systemVersion.majorVersion).\(systemVersion.minorVersion).\(systemVersion.patchVersion)"
        )
        lines.append("Whisky Version: \(buildNumber.isEmpty ? whiskyVersion : "\(whiskyVersion) (\(buildNumber))")")
        lines.append("WhiskyWine Installed: \(WhiskyWineInstaller.isWhiskyWineInstalled() ? "yes" : "no")")
        if let runtimeVersion = WhiskyWineInstaller.whiskyWineVersion() {
            lines.append("WhiskyWine Version: \(runtimeVersion)")
        }
        lines.append("")
    }

    private func appendFilesystemDiagnostics(into lines: inout [String], request: BottleCreationRequest) {
        let fileManager = FileManager.default
        let targetExists = fileManager
            .fileExists(atPath: request.bottleURL.path(percentEncoded: false)) ? "yes" : "no"
        let newDirExists = fileManager
            .fileExists(atPath: request.newBottleDir.path(percentEncoded: false)) ? "yes" : "no"

        lines.append("[FILESYSTEM]")
        lines.append("Target folder exists: \(targetExists)")
        lines.append("New bottle dir exists: \(newDirExists)")
        lines.append("Bottle list file: \(redactHome(BottleData.bottleEntriesDir))")
        lines.append("")
    }

    private func appendErrorDiagnostics(into lines: inout [String], error: Error) {
        let nsError = error as NSError
        lines.append("[ERROR]")
        lines.append("Error: \(nsError.localizedDescription)")
        lines.append("NSError: domain=\(nsError.domain) code=\(nsError.code)")
    }

    private func redactHome(_ url: URL) -> String {
        let path = url.path(percentEncoded: false)
        let home = FileManager.default.homeDirectoryForCurrentUser.path(percentEncoded: false)
        return path.replacingOccurrences(of: home, with: "~")
    }
}
