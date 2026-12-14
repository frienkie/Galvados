//
//  GPTKSettingsSection.swift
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

import SwiftUI
import UniformTypeIdentifiers
import GalvadosKit

struct GPTKSettingsSection: View {
    @State private var storedRecord: GPTKStoreRecord?
    @State private var runtimeCapable = false
    @State private var readiness: D3DMetalReadiness = .available
    @State private var showEngineNeeded = false
    @State private var isBusy = false
    @State private var showImporter = false
    @State private var errorAlertTitle: LocalizedStringKey = "settings.gptk.import.failed"
    @State private var actionError: String?
    @State private var storeFailure: String?

    var body: some View {
        Section {
            if let storedRecord {
                LabeledContent("settings.gptk.version", value: storedRecord.gptkVersion)
                if let storeFailure {
                    VStack(alignment: .leading, spacing: 4) {
                        Label("settings.gptk.unverified", systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                        Text(storeFailure)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("settings.gptk.status.none")
                    .foregroundStyle(.secondary)
                importHelp
            }

            if readiness.needsCapableEngine {
                engineNeededNote
            }

            HStack {
                Button("settings.gptk.import") {
                    showImporter = true
                }
                .disabled(isBusy)

                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                }

                if storedRecord != nil {
                    Button("settings.gptk.remove", role: .destructive) {
                        removePayload()
                    }
                    .disabled(isBusy)
                }
            }
        } header: {
            Text("settings.gptk")
        } footer: {
            if runtimeCapable {
                Text("settings.gptk.capability.ok")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .task {
            let result = await Task.detached(priority: .utility) {
                let verdict = GPTKImporter.verifyAndDeployStoredPayloadIfMissing()
                let failure: String? = if case let .failed(reason) = verdict { reason } else { nil }
                return (failure, Self.readStatusSnapshot())
            }.value
            storeFailure = result.0
            applyStatusSnapshot(result.1)
        }
        .fileImporter(
            isPresented: $showImporter,
            allowedContentTypes: [.diskImage, .folder, .applicationBundle]
        ) { result in
            guard case let .success(url) = result else { return }
            importPayload(from: url)
        }
        .alert(
            errorAlertTitle,
            isPresented: .init(
                get: { actionError != nil },
                set: { isPresented in
                    if !isPresented {
                        actionError = nil
                    }
                }
            )
        ) {
            Button("button.ok", role: .cancel) {}
        } message: {
            Text(actionError ?? "")
        }
        .alert("settings.gptk.imported.engineNeeded.title", isPresented: $showEngineNeeded) {
            Button("button.ok", role: .cancel) {}
        } message: {
            Text("settings.gptk.imported.engineNeeded.message")
        }
    }

    private var importHelp: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("settings.gptk.import.help")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            if let url = URL(string: "https://developer.apple.com/games/game-porting-toolkit/") {
                Link("settings.gptk.download", destination: url)
                    .font(.callout)
            }
        }
    }

    private var engineNeededNote: some View {
        let message: LocalizedStringKey = readiness == .engineNotCapable && storeFailure == nil
            ? "settings.gptk.engine.needed"
            : "settings.gptk.engine.alsoNeeded"
        return Label(message, systemImage: "info.circle")
            .font(.callout)
    }

    private struct StatusSnapshot {
        let storedRecord: GPTKStoreRecord?
        let runtimeCapable: Bool
        let readiness: D3DMetalReadiness
    }

    private nonisolated static func readStatusSnapshot() -> StatusSnapshot {
        let record = GPTKImporter.storedRecord()
        let capable = GPTKImporter.isRuntimeGPTKCapable()
        let present = WhiskyWineInstaller.isD3DMetalInstalled()
        let readiness = D3DMetalReadiness(
            payloadImported: record != nil,
            engineCapable: capable,
            payloadInRuntime: present
        )
        return StatusSnapshot(storedRecord: record, runtimeCapable: capable, readiness: readiness)
    }

    @MainActor
    private func applyStatusSnapshot(_ snapshot: StatusSnapshot) {
        storedRecord = snapshot.storedRecord
        runtimeCapable = snapshot.runtimeCapable
        readiness = snapshot.readiness
    }

    private func importPayload(from url: URL) {
        isBusy = true
        Task.detached(priority: .userInitiated) {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            var mounts: [URL] = []
            do {
                let resolved = try GPTKDiskImage.resolvePayload(at: url)
                mounts = resolved.mounts
                let payload = try GPTKImporter.validatePayload(at: resolved.libRoot)
                try GPTKImporter.importPayload(payload)
                if GPTKImporter.isRuntimeGPTKCapable() {
                    try GPTKImporter.deployStoredPayload()
                }
                for mount in mounts.reversed() {
                    GPTKDiskImage.detach(mount)
                }
                let snapshot = Self.readStatusSnapshot()
                await MainActor.run {
                    isBusy = false
                    storeFailure = nil
                    applyStatusSnapshot(snapshot)
                    showEngineNeeded = readiness.needsCapableEngine
                }
            } catch {
                for mount in mounts.reversed() {
                    GPTKDiskImage.detach(mount)
                }
                let snapshot = Self.readStatusSnapshot()
                await MainActor.run {
                    isBusy = false
                    errorAlertTitle = "settings.gptk.import.failed"
                    actionError = error.localizedDescription
                    applyStatusSnapshot(snapshot)
                }
            }
        }
    }

    private func removePayload() {
        isBusy = true
        Task.detached(priority: .userInitiated) {
            let failure: String?
            do {
                try GPTKImporter.removeDeployedPayload()
                try GPTKImporter.removeStore()
                failure = nil
            } catch {
                failure = error.localizedDescription
            }
            let snapshot = Self.readStatusSnapshot()
            await MainActor.run {
                isBusy = false
                if let failure {
                    errorAlertTitle = "alert.message"
                    actionError = failure
                } else {
                    storeFailure = nil
                }
                applyStatusSnapshot(snapshot)
            }
        }
    }
}
