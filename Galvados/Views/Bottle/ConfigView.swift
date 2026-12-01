//
//  ConfigView.swift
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
import AppKit
import GalvadosKit

enum LoadingState {
    case loading
    case modifying
    case success
    case failed
}

struct ConfigView: View {
    // 静态缓存硬件 DXR 支持检测，避免 SwiftUI 每次重绘重复获取 Metal 默认设备
    private static let deviceSupportsDXR: Bool = MTLCreateSystemDefaultDevice()?.supportsFamily(.apple9) ?? false

    @ObservedObject var bottle: Bottle
    @State private var buildVersion: Int = 0
    @State private var retinaMode: Bool = false
    @State private var lastSavedRetinaMode: Bool = false
    @State private var dpiConfig: Int = 96
    @State private var lastSavedDpiConfig: Int = 96
    @State private var lastSavedWinVersion: WinVersion?
    @State private var winVersionLoadingState: LoadingState = .loading
    @State private var buildVersionLoadingState: LoadingState = .loading
    @State private var retinaModeLoadingState: LoadingState = .loading
    @State private var dpiConfigLoadingState: LoadingState = .loading
    @State private var dpiSheetPresented: Bool = false
    @State private var showWinetricksSheet: Bool = false
    @State private var d3dMetalReadiness: D3DMetalReadiness = D3DMetalReadiness.current()
    @AppStorage("wineSectionExpanded") private var wineSectionExpanded: Bool = true
    @AppStorage("dxvkSectionExpanded") private var dxvkSectionExpanded: Bool = true
    @AppStorage("metalSectionExpanded") private var metalSectionExpanded: Bool = true

    var body: some View {
        Form {
            Section("config.title.tools") {
                NavigationLink(value: BottleStage.programs) {
                    Label("tab.programs", systemImage: "list.bullet")
                }
            }
            Section("config.title.wine", isExpanded: $wineSectionExpanded) {
                SettingItemView(title: "config.winVersion", loadingState: winVersionLoadingState) {
                    Picker("config.winVersion", selection: $bottle.settings.windowsVersion) {
                        ForEach(WinVersion.allCases.reversed(), id: \.self) {
                            Text($0.pretty())
                        }
                    }
                }
                Picker("locale.title", selection: $bottle.settings.locale) {
                    ForEach(Locales.allCases, id: \.self) { locale in
                        Text(locale.pretty()).id(locale)
                    }
                }
                SettingItemView(title: "config.buildVersion", loadingState: buildVersionLoadingState) {
                    TextField("config.buildVersion", value: $buildVersion, formatter: NumberFormatter())
                        .multilineTextAlignment(.trailing)
                        .textFieldStyle(PlainTextFieldStyle())
                        .onSubmit {
                            guard buildVersion > 0 else { return }
                            buildVersionLoadingState = .modifying
                            Task(priority: .userInitiated) {
                                do {
                                    try await Wine.changeBuildVersion(bottle: bottle, version: buildVersion)
                                    buildVersionLoadingState = .success
                                } catch {
                                    print("Failed to change build version")
                                    buildVersionLoadingState = .failed
                                }
                            }
                        }
                }
                SettingItemView(title: "config.retinaMode", loadingState: retinaModeLoadingState) {
                    Toggle("config.retinaMode", isOn: $retinaMode)
                        .onChange(of: retinaMode) { _, newValue in
                            guard retinaModeLoadingState == .success,
                                  newValue != lastSavedRetinaMode else { return }
                            lastSavedRetinaMode = newValue
                            Task(priority: .userInitiated) {
                                retinaModeLoadingState = .modifying
                                do {
                                    try await Wine.changeRetinaMode(bottle: bottle, retinaMode: newValue)
                                    retinaModeLoadingState = .success
                                } catch {
                                    print("Failed to change retina mode: \(error)")
                                    retinaModeLoadingState = .failed
                                }
                            }
                        }
                }
                Picker("config.enhancedSync", selection: $bottle.settings.enhancedSync) {
                    Text("config.enhancedSync.none").tag(EnhancedSync.none)
                    Text("config.enhacnedSync.esync").tag(EnhancedSync.esync)
                    Text("config.enhacnedSync.msync").tag(EnhancedSync.msync)
                }
                SettingItemView(title: "config.dpi", loadingState: dpiConfigLoadingState) {
                    Button("config.inspect") {
                        dpiSheetPresented = true
                    }
                    .sheet(isPresented: $dpiSheetPresented) {
                        DPIConfigSheetView(
                            dpiConfig: $dpiConfig,
                            isRetinaMode: $retinaMode,
                            presented: $dpiSheetPresented
                        )
                    }
                }
                Toggle(isOn: $bottle.settings.avxEnabled) {
                    VStack(alignment: .leading) {
                        Text("config.avx")
                        if bottle.settings.avxEnabled {
                            HStack(alignment: .firstTextBaseline) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .symbolRenderingMode(.multicolor)
                                    .font(.subheadline)
                                Text("config.avx.warning")
                                    .fontWeight(.light)
                                    .font(.subheadline)
                            }
                        }
                    }
                }
            }
            Section("config.title.dxvk", isExpanded: $dxvkSectionExpanded) {
                Picker("config.graphicsBackend", selection: $bottle.settings.graphicsBackend) {
                    ForEach(GraphicsBackend.allCases, id: \.self) { backend in
                        Text(backend.pretty()).tag(backend)
                    }
                }
                if (bottle.settings.graphicsBackend == .d3dMetal && !d3dMetalReadiness.isAvailable)
                    || d3dMetalReadiness == .engineNotCapable {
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
                Toggle(isOn: $bottle.settings.dxvkAsync) {
                    Text("config.dxvk.async")
                }
                .disabled(bottle.settings.graphicsBackend != .dxvk)
                Picker("config.dxvkHud", selection: $bottle.settings.dxvkHud) {
                    Text("config.dxvkHud.full").tag(DXVKHUD.full)
                    Text("config.dxvkHud.partial").tag(DXVKHUD.partial)
                    Text("config.dxvkHud.fps").tag(DXVKHUD.fps)
                    Text("config.dxvkHud.off").tag(DXVKHUD.off)
                }
                .disabled(bottle.settings.graphicsBackend != .dxvk)
            }
            Section("config.title.metal", isExpanded: $metalSectionExpanded) {
                Toggle(isOn: $bottle.settings.metalHud) {
                    Text("config.metalHud")
                }
                Toggle(isOn: $bottle.settings.metalTrace) {
                    Text("config.metalTrace")
                    Text("config.metalTrace.info")
                }
                if Self.deviceSupportsDXR {
                    Toggle(isOn: $bottle.settings.dxrEnabled) {
                        Text("config.dxr")
                        Text("config.dxr.info")
                    }
                }
                if bottle.settings.graphicsBackend == .d3dMetal {
                    Toggle(isOn: $bottle.settings.metalFX) {
                        Text("config.metalFX")
                        Text("config.metalFX.info")
                    }
                    Toggle(isOn: $bottle.settings.metal4Enabled) {
                        Text("config.metal4")
                        Text("config.metal4.info")
                    }
                    Toggle(isOn: $bottle.settings.frameGeneration) {
                        Text("config.frameGeneration")
                        Text("config.frameGeneration.info")
                    }
                    .disabled(!bottle.settings.metalFX)
                }
            }
        }
        .formStyle(.grouped)
        .animation(.whiskyDefault, value: wineSectionExpanded)
        .animation(.whiskyDefault, value: dxvkSectionExpanded)
        .animation(.whiskyDefault, value: metalSectionExpanded)
        .animation(.whiskyDefault, value: bottle.settings.graphicsBackend)
        .bottomBar {
            HStack {
                Button("button.cDrive") {
                    bottle.openCDrive()
                }
                Button("button.terminal") {
                    bottle.openTerminal()
                }
                Button("button.winetricks") {
                    showWinetricksSheet.toggle()
                }
                Button("button.runCommand") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = true
                    panel.canChooseDirectories = false
                    panel.allowsMultipleSelection = false
                    panel.begin { result in
                        guard result == .OK, let url = panel.url else { return }
                        Task(priority: .userInitiated) {
                            do {
                                if url.pathExtension.lowercased() == "bat" {
                                    try await Wine.runBatchFile(url: url, bottle: bottle)
                                } else {
                                    try await Wine.runProgram(at: url, bottle: bottle)
                                }
                            } catch {
                                print("Failed to run command: \(error)")
                            }
                        }
                    }
                }
                Spacer()
                Button("config.controlPanel") {
                    Task(priority: .userInitiated) {
                        do {
                            try await Wine.control(bottle: bottle)
                        } catch {
                            print("Failed to launch control")
                        }
                    }
                }
                Button("config.regedit") {
                    Task(priority: .userInitiated) {
                        do {
                            try await Wine.regedit(bottle: bottle)
                        } catch {
                            print("Failed to launch regedit")
                        }
                    }
                }
                Button("config.winecfg") {
                    Task(priority: .userInitiated) {
                        do {
                            try await Wine.cfg(bottle: bottle)
                        } catch {
                            print("Failed to launch winecfg")
                        }
                    }
                }
            }
            .padding()
        }
        .sheet(isPresented: $showWinetricksSheet) {
            WinetricksView(bottle: bottle)
        }
        .navigationTitle("\(bottle.settings.name) - \(String(localized: "sidebar.containerSettings"))")
        .onAppear {
            d3dMetalReadiness = D3DMetalReadiness.current()
            lastSavedWinVersion = bottle.settings.windowsVersion
            winVersionLoadingState = .success

            loadBuildName()

            Task(priority: .userInitiated) {
                do {
                    let loadedRetina = try await Wine.retinaMode(bottle: bottle)
                    lastSavedRetinaMode = loadedRetina
                    retinaMode = loadedRetina
                    retinaModeLoadingState = .success
                } catch {
                    print(error)
                    retinaModeLoadingState = .failed
                }
            }
            Task(priority: .userInitiated) {
                do {
                    // Default Windows DPI is 96 when LogPixels has not been customized yet.
                    let resolvedDpi = try await Wine.dpiResolution(bottle: bottle) ?? 96
                    lastSavedDpiConfig = resolvedDpi
                    dpiConfig = resolvedDpi
                    dpiConfigLoadingState = .success
                } catch {
                    print(error)
                    // If DPI has not yet been edited, there will be no registry entry
                    lastSavedDpiConfig = 96
                    dpiConfig = 96
                    dpiConfigLoadingState = .success
                }
            }
        }
        .onChange(of: bottle.settings.windowsVersion) { _, newValue in
            if winVersionLoadingState == .success, newValue != lastSavedWinVersion {
                let previousVersion = lastSavedWinVersion
                winVersionLoadingState = .loading
                buildVersionLoadingState = .loading
                Task(priority: .userInitiated) {
                    do {
                        try await Wine.changeWinVersion(bottle: bottle, win: newValue)
                        lastSavedWinVersion = newValue
                        winVersionLoadingState = .success
                        loadBuildName()
                    } catch {
                        print(error)
                        winVersionLoadingState = .failed
                        if let previousVersion {
                            bottle.settings.windowsVersion = previousVersion
                        }
                    }
                }
            }
        }
        .onChange(of: bottle.settings.enhancedSync) { _, _ in
            Wine.handleEnhancedSyncChange(for: bottle)
        }
        .onChange(of: dpiConfig) {
            if dpiConfigLoadingState == .success, dpiConfig != lastSavedDpiConfig {
                lastSavedDpiConfig = dpiConfig
                Task(priority: .userInitiated) {
                    dpiConfigLoadingState = .modifying
                    do {
                        try await Wine.changeDpiResolution(bottle: bottle, dpi: dpiConfig)
                        dpiConfigLoadingState = .success
                    } catch {
                        print(error)
                        dpiConfigLoadingState = .failed
                    }
                }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .gptkStateDidChange)) { _ in
            d3dMetalReadiness = D3DMetalReadiness.current()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            d3dMetalReadiness = D3DMetalReadiness.current()
        }
    }

    private var d3dMetalWarningKey: LocalizedStringKey {
        guard bottle.settings.graphicsBackend == .d3dMetal else {
            return "config.d3dMetal.warning.needsEngine"
        }
        switch d3dMetalReadiness {
        case .engineNotCapable, .payloadAndEngineMissing:
            return "config.d3dMetal.warning.needsEngine"
        case .payloadNotDeployed:
            return "config.d3dMetal.warning.needsSetup"
        case .payloadMissing, .available:
            return "config.d3dMetal.warning.needsPayload"
        }
    }

    func loadBuildName() {
        Task(priority: .userInitiated) {
            do {
                if let buildVersionString = try await Wine.buildVersion(bottle: bottle) {
                    buildVersion = Int(buildVersionString) ?? 0
                } else {
                    buildVersion = 0
                }

                buildVersionLoadingState = .success
            } catch {
                print(error)
                buildVersionLoadingState = .failed
            }
        }
    }
}

struct DPIConfigSheetView: View {
    @Binding var dpiConfig: Int
    @Binding var isRetinaMode: Bool
    @Binding var presented: Bool
    @State var stagedChanges: Float
    @FocusState var textFocused: Bool

    init(dpiConfig: Binding<Int>, isRetinaMode: Binding<Bool>, presented: Binding<Bool>) {
        self._dpiConfig = dpiConfig
        self._isRetinaMode = isRetinaMode
        self._presented = presented
        self.stagedChanges = Float(dpiConfig.wrappedValue)
    }

    var body: some View {
        VStack {
            HStack {
                Text("configDpi.title")
                    .fontWeight(.bold)
                Spacer()
            }
            Divider()
            GroupBox(label: Label("configDpi.preview", systemImage: "text.magnifyingglass")) {
                VStack {
                    HStack {
                        Text("configDpi.previewText")
                            .padding(16)
                            .font(.system(size:
                                (10 * CGFloat(stagedChanges)) / 72 *
                                          (isRetinaMode ? 0.5 : 1)
                            ))
                        Spacer()
                    }
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: 80)
            }
            HStack {
                Slider(value: $stagedChanges, in: 96...480, step: 24, onEditingChanged: { _ in
                    textFocused = false
                })
                TextField(String(), value: $stagedChanges, format: .number)
                    .frame(width: 40)
                    .focused($textFocused)
                Text("configDpi.dpi")
            }
            Spacer()
            HStack {
                Spacer()
                Button("create.cancel") {
                    presented = false
                }
                .keyboardShortcut(.cancelAction)
                Button("button.ok") {
                    dpiConfig = min(480, max(96, Int(stagedChanges.rounded())))
                    presented = false
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: ViewWidth.medium, height: 240)
    }
}

struct SettingItemView<Content: View>: View {
    let title: String.LocalizationValue
    let loadingState: LoadingState
    @ViewBuilder var content: () -> Content

    @Namespace private var viewId
    @Namespace private var progressViewId

    var body: some View {
        HStack {
            Text(String(localized: title))
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

            HStack {
                switch loadingState {
                case .loading, .modifying:
                    ProgressView()
                        .progressViewStyle(.circular)
                        .controlSize(.small)
                        .matchedGeometryEffect(id: progressViewId, in: viewId)
                case .success:
                    content()
                        .labelsHidden()
                        .disabled(loadingState != .success)
                case .failed:
                    Text("config.notAvailable")
                        .font(.caption).foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                }
            }.animation(.default, value: loadingState)
        }
    }
}
