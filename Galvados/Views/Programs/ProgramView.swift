//
//  ProgramView.swift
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

import Darwin
import SwiftUI
import GalvadosKit
import UniformTypeIdentifiers

private struct DetectedWinetricksItem: Identifiable {
    let id = UUID()
    let report: WinetricksDetectionReport
}

struct ProgramView: View {
    @ObservedObject var program: Program
    @State var cachedIconImage: Image?
    @State private var checkingWrapper = false
    @State private var wrapperError: LocalizedStringKey?
    @State private var confirmWrapperRemoval = false
    @State private var detectingWinetricks = false
    @State private var detectedWinetricksItem: DetectedWinetricksItem?
    @State private var detectedBackend: GraphicsBackend?
    @State private var d3dMetalReadiness: D3DMetalReadiness = .available
    @State private var backendRefreshTask: Task<Void, Never>?
    @State private var argumentsDraft: String
    @State private var argumentsSyncTask: Task<Void, Never>?
    @State private var envFlushHandle = EnvironmentFlushHandle()
    @AppStorage("configSectionExapnded") private var configSectionExpanded: Bool = true
    @AppStorage("envArgsSectionExpanded") private var envArgsSectionExpanded: Bool = true

    init(program: Program) {
        self.program = program
        self._argumentsDraft = State(initialValue: program.settings.arguments)
    }

    private var supportsWrapperInstallation: Bool { program.url.pathExtension.lowercased() == "exe" }
    private var effectiveSelectedBackend: GraphicsBackend? {
        program.graphicsBackend.explicitBackend ?? detectedBackend
    }

    private var d3dMetalWarningKey: LocalizedStringKey {
        switch d3dMetalReadiness {
        case .engineNotCapable, .payloadAndEngineMissing:
            return "config.d3dMetal.warning.needsEngine"
        case .payloadNotDeployed:
            return "config.d3dMetal.warning.needsSetup"
        case .payloadMissing, .available:
            return "config.d3dMetal.warning.needsPayload"
        }
    }

    private func checkForWrapper(reportResult: Bool) {
        guard !checkingWrapper, !program.isLaunching else { return }
        flushPendingEdits()
        let executable = program.url
        let shouldInstall = program.enhancedCompatibilityMode && program.installGraphicsWrappers
        let environment = program.generateEnvironment()
        checkingWrapper = true
        Task { @MainActor in
            defer { checkingWrapper = false }
            do {
                guard environment["WINEPREFIX", default: program.bottle.url.path] == program.bottle.url.path else {
                    wrapperError = "program.wrapper.error.prefix"
                    return
                }
                let overrides = environment["WINEDLLOVERRIDES"]
                switch try await WineLegacyWrapperInstaller.scan(executable: executable, overrides: overrides) {
                case .installed:
                    if reportResult { wrapperError = "program.wrapper.alreadyInstalled" }
                case .noMatch:
                    if reportResult { wrapperError = "program.wrapper.noMatch" }
                case .install(let plan):
                    guard shouldInstall else { return }
                    let folder = executable.deletingLastPathComponent()
                    guard let selection = await authorizeWrapperFolder(folder, plan: plan) else { return }
                    let accessing = selection.startAccessingSecurityScopedResource()
                    defer { if accessing { selection.stopAccessingSecurityScopedResource() } }
                    let receipts = try await WineLegacyWrapperInstaller.install(
                        plan, executable: executable, authorizedDirectory: selection, overrides: overrides
                    )
                    program.installedGraphicsWrapperFiles.merge(receipts, uniquingKeysWith: { _, new in new })
                    wrapperError = "program.wrapper.installed"
                }
            } catch is CancellationError {
                return
            } catch {
                wrapperError = wrapperMessage(for: error)
            }
        }
    }

    private func removeManagedWrappers() {
        guard !checkingWrapper, !program.isLaunching, !program.installedGraphicsWrapperFiles.isEmpty else { return }
        let executable = program.url
        let receipts = program.installedGraphicsWrapperFiles
        checkingWrapper = true
        Task { @MainActor in
            defer { checkingWrapper = false }
            do {
                let folder = executable.deletingLastPathComponent()
                guard let selection = await authorizeWrapperRemovalFolder(folder) else { return }
                let accessing = selection.startAccessingSecurityScopedResource()
                defer { if accessing { selection.stopAccessingSecurityScopedResource() } }
                try await WineLegacyWrapperInstaller.removeManagedFiles(
                    receipts, executable: executable, authorizedDirectory: selection
                )
                program.installedGraphicsWrapperFiles = [:]
                wrapperError = "program.wrapper.removed"
            } catch is CancellationError {
                return
            } catch {
                wrapperError = wrapperMessage(for: error)
            }
        }
    }

    private func authorizeWrapperRemovalFolder(_ folder: URL) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "program.wrapper.remove.title")
        panel.message = String(localized: "program.wrapper.remove.message")
        panel.prompt = String(localized: "program.wrapper.remove.action")
        panel.directoryURL = folder
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        return await withCheckedContinuation { continuation in
            let completion: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            if let window = NSApp.keyWindow {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }

    private func authorizeWrapperFolder(
        _ folder: URL, plan: WineLegacyWrapperInstaller.Plan
    ) async -> URL? {
        let panel = NSOpenPanel()
        panel.title = String(localized: "program.wrapper.authorize.title")
        panel.message = switch plan.target {
        case .directDraw: String(localized: "program.wrapper.authorize.cnc")
        case .direct3D8, .direct3D8And9, .direct3D9: String(localized: "program.wrapper.authorize.dxwrapper")
        }
        panel.prompt = String(localized: "program.wrapper.authorize.install")
        panel.directoryURL = folder
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = false
        panel.allowsMultipleSelection = false
        return await withCheckedContinuation { continuation in
            let completion: (NSApplication.ModalResponse) -> Void = { response in
                continuation.resume(returning: response == .OK ? panel.url : nil)
            }
            if let window = NSApp.keyWindow {
                panel.beginSheetModal(for: window, completionHandler: completion)
            } else {
                panel.begin(completionHandler: completion)
            }
        }
    }

    private func wrapperMessage(for error: Error) -> LocalizedStringKey {
        if let failure = error as? WineLegacyWrapperInstaller.Failure {
            return switch failure {
            case .folderMismatch: "program.wrapper.error.folder"
            case .filesConflict: "program.wrapper.error.conflict"
            case .executableChanged: "program.wrapper.error.changed"
            case .incompatibleOverrides: "program.wrapper.error.override"
            case .invalidDownload: "program.wrapper.error.download"
            case .gameInUse: "program.wrapper.error.inUse"
            case .managedFilesChanged, .removalIncomplete: "program.wrapper.error.remove"
            }
        }
        let error = error as NSError
        if (error.domain == NSCocoaErrorDomain && [NSFileReadNoPermissionError, NSFileWriteNoPermissionError].contains(error.code))
            || (error.domain == NSPOSIXErrorDomain && [Int(EACCES), Int(EPERM), Int(EROFS)].contains(error.code)) {
            return "program.wrapper.error.permission"
        }
        return "program.wrapper.error.generic"
    }

    var body: some View {
        Form {
            Section("program.config", isExpanded: $configSectionExpanded) {
                Picker("locale.title", selection: $program.settings.locale) {
                    ForEach(Locales.allCases, id: \.self) { locale in
                        Text(locale.pretty()).id(locale)
                    }
                }
                Picker("config.graphicsBackend", selection: $program.graphicsBackend) {
                    ForEach(ProgramGraphicsBackend.allCases, id: \.self) { backend in
                        Text(backend.pretty()).tag(backend)
                    }
                }
                .disabled(program.isLaunching)
                if program.graphicsBackend == .auto, let detectedBackend {
                    Text(String(format: String(localized: "program.graphicsBackend.detected"), detectedBackend.pretty()))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if effectiveSelectedBackend == .d3dMetal, !d3dMetalReadiness.isAvailable {
                    HStack(alignment: .firstTextBaseline) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .symbolRenderingMode(.multicolor)
                            .font(.subheadline)
                        Text(d3dMetalWarningKey)
                            .fontWeight(.light)
                            .font(.subheadline)
                        Spacer()
                        if d3dMetalReadiness.needsPayload || d3dMetalReadiness == .payloadNotDeployed {
                            SettingsLink {
                                Text("settings.gptk.openSettings")
                            }
                            .controlSize(.small)
                        }
                    }
                }
                Toggle("program.enhancedCompatibilityMode", isOn: Binding(
                    get: { program.enhancedCompatibilityMode },
                    set: { enabled in
                        program.enhancedCompatibilityMode = enabled
                        if !enabled {
                            program.installGraphicsWrappers = false
                            if !program.installedGraphicsWrapperFiles.isEmpty { confirmWrapperRemoval = true }
                        }
                        if enabled && program.installGraphicsWrappers && supportsWrapperInstallation {
                            checkForWrapper(reportResult: false)
                        }
                    }
                ))
                .toggleStyle(.switch)
                .help("program.enhancedCompatibilityMode.help")
                .disabled(checkingWrapper || program.isLaunching)
                if supportsWrapperInstallation {
                    if program.enhancedCompatibilityMode {
                        Toggle("program.wrapper.installToggle", isOn: Binding(
                            get: { program.installGraphicsWrappers },
                            set: { enabled in
                                program.installGraphicsWrappers = enabled
                                if enabled {
                                    checkForWrapper(reportResult: true)
                                } else if !program.installedGraphicsWrapperFiles.isEmpty {
                                    confirmWrapperRemoval = true
                                } else {
                                    let executableURL = program.url
                                    Task { @MainActor in
                                        let hasFiles = await Task.detached(priority: .userInitiated) {
                                            WineLegacyWrapperInstaller.hasExistingWrapperFiles(beside: executableURL)
                                        }.value
                                        if hasFiles {
                                            wrapperError = "program.wrapper.removalUnavailable"
                                        }
                                    }
                                }
                            }
                        ))
                        .toggleStyle(.switch)
                        .help("program.wrapper.installToggle.help")
                        .disabled(checkingWrapper || program.isLaunching)
                        if checkingWrapper {
                            ProgressView("program.wrapper.checking")
                                .controlSize(.small)
                        }
                    }
                    Toggle("program.emulateModeset", isOn: $program.emulateModeset)
                        .toggleStyle(.switch)
                        .help("program.emulateModeset.help")
                    HStack {
                        Button("program.winetricks.detect") {
                            detectWinetricksDependencies()
                        }
                        .disabled(detectingWinetricks || checkingWrapper || program.isLaunching)
                        if detectingWinetricks {
                            Spacer()
                            ProgressView("program.winetricks.detecting")
                                .controlSize(.small)
                        }
                    }
                }
            }
            Section {
                VStack {
                    HStack {
                        Text("program.args")
                        Spacer()
                    }
                    TextField("program.args", text: $argumentsDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(.body, design: .monospaced))
                        .labelsHidden()
                        .onChange(of: argumentsDraft) {
                            scheduleArgumentsSync()
                        }
                        .onSubmit {
                            flushPendingEdits()
                        }
                }
            }
            EnvironmentArgView(program: program, isExpanded: $envArgsSectionExpanded, flushHandle: envFlushHandle)
        }
        .sheet(item: $detectedWinetricksItem) { item in
            WinetricksDetectionSheet(
                bottle: program.bottle,
                programName: program.name,
                report: item.report
            )
        }
        .alert("program.wrapper.title", isPresented: Binding(
            get: { wrapperError != nil },
            set: { if !$0 { wrapperError = nil } }
        )) {
            Button("button.ok", role: .cancel) { wrapperError = nil }
        } message: {
            if let wrapperError { Text(wrapperError) }
        }
        .confirmationDialog(
            "program.wrapper.remove.confirm.title",
            isPresented: $confirmWrapperRemoval,
            titleVisibility: .visible
        ) {
            Button("program.wrapper.remove.confirm.action", role: .destructive) { removeManagedWrappers() }
            Button("button.cancel", role: .cancel) {}
        } message: {
            Text("program.wrapper.remove.confirm.message")
        }
        .bottomBar {
            HStack {
                Spacer()
                Button("button.showInFinder") {
                    NSWorkspace.shared.activateFileViewerSelecting([program.url])
                }
                Button("button.createShortcut") {
                    flushPendingEdits()
                    let panel = NSSavePanel()
                    let applicationDir = FileManager.default.urls(for: .applicationDirectory, in: .localDomainMask)[0]
                    let name = program.name.replacingOccurrences(of: ".exe", with: "")
                    panel.directoryURL = applicationDir
                    panel.canCreateDirectories = true
                    panel.allowedContentTypes = [UTType.applicationBundle]
                    panel.allowsOtherFileTypes = false
                    panel.isExtensionHidden = true
                    panel.nameFieldStringValue = name + ".app"
                    panel.begin { result in
                        if result == .OK {
                            if let url = panel.url {
                                let name = url.deletingPathExtension().lastPathComponent
                                Task(priority: .userInitiated) {
                                    await ProgramShortcut.createShortcut(program, app: url, name: name)
                                }
                            }
                        }
                    }
                }
                Button("button.run") {
                    flushPendingEdits()
                    program.run()
                }
                .disabled(program.isLaunching || checkingWrapper)
                if program.isLaunching {
                    Spacer()
                        .frame(width: 10)
                    ProgressView()
                        .controlSize(.small)
                }
            }
            .padding()
        }
        .toolbar {
            if let image = cachedIconImage {
                ToolbarItem(id: "ProgramViewIcon", placement: .navigation) {
                    image
                        .resizable()
                        .frame(width: 25, height: 25)
                        .padding(.trailing, 5)
                }
            } else {
                ToolbarItem(id: "ProgramViewIcon", placement: .navigation) {
                    Image(systemName: "app.dashed")
                        .resizable()
                        .frame(width: 25, height: 25)
                        .padding(.trailing, 5)
                }
            }
        }
        .navigationTitle(program.name)
        .formStyle(.grouped)
        .animation(.whiskyDefault, value: configSectionExpanded)
        .animation(.whiskyDefault, value: envArgsSectionExpanded)
        .task {
            let targetProgram = program
            async let readinessTask = Task.detached(priority: .utility) {
                D3DMetalReadiness.current()
            }.value
            async let iconTask: NSImage? = Task.detached(priority: .utility) {
                targetProgram.peFile?.bestIcon()
            }.value
            async let backendTask: GraphicsBackend? = targetProgram.graphicsBackend == .auto
                ? Task.detached(priority: .utility) {
                    Wine.recommendGraphicsBackend(for: targetProgram.url)
                }.value
                : nil
            let (readiness, fetchedImage, recommended) = await (readinessTask, iconTask, backendTask)
            guard !Task.isCancelled else { return }
            d3dMetalReadiness = readiness
            if let fetchedImage {
                self.cachedIconImage = Image(nsImage: fetchedImage)
            }
            if let recommended {
                self.detectedBackend = recommended
            }
        }
        .onChange(of: program.graphicsBackend) { _, newValue in
            if newValue == .auto, detectedBackend == nil {
                refreshBackendDetection()
            }
        }
        .onChange(of: program.settings.arguments) { _, newValue in
            if newValue != argumentsDraft {
                argumentsDraft = newValue
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .gptkStateDidChange)) { _ in
            refreshBackendDetection()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshBackendDetection()
        }
        .onDisappear {
            backendRefreshTask?.cancel()
            flushPendingEdits()
        }
    }

    private func scheduleArgumentsSync() {
        argumentsSyncTask?.cancel()
        let snapshot = argumentsDraft
        argumentsSyncTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            if program.settings.arguments != snapshot {
                program.settings.arguments = snapshot
            }
        }
    }

    private func flushPendingEdits() {
        argumentsSyncTask?.cancel()
        argumentsSyncTask = nil
        if program.settings.arguments != argumentsDraft {
            program.settings.arguments = argumentsDraft
        }
        envFlushHandle.flush?()
    }

    private func refreshBackendDetection() {
        backendRefreshTask?.cancel()
        let programURL = program.url
        let needsBackendDetection = program.graphicsBackend == .auto
        backendRefreshTask = Task {
            async let readinessTask = Task.detached(priority: .utility) {
                D3DMetalReadiness.current()
            }.value
            async let backendTask: GraphicsBackend? = needsBackendDetection
                ? Task.detached(priority: .utility) {
                    Wine.recommendGraphicsBackend(for: programURL)
                }.value
                : nil
            let (readiness, recommended) = await (readinessTask, backendTask)
            guard !Task.isCancelled else { return }
            d3dMetalReadiness = readiness
            if let recommended {
                detectedBackend = recommended
            }
        }
    }

    private func detectWinetricksDependencies() {
        guard !detectingWinetricks else { return }
        detectingWinetricks = true
        let executableURL = program.url
        let bottleURL = program.bottle.url
        Task { @MainActor in
            let report = await Task.detached(priority: .userInitiated) {
                WineWinetricksDetector.inspect(executable: executableURL, bottleURL: bottleURL)
            }.value
            detectingWinetricks = false
            detectedWinetricksItem = DetectedWinetricksItem(report: report)
        }
    }
}
