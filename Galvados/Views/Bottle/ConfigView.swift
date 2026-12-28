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
    private static let buildVersionFormatter = NumberFormatter()

    @ObservedObject var bottle: Bottle
    @State private var buildVersion: Int = 0
    @State private var displayScalingMode: DisplayScalingMode = .standard
    @State private var lastSavedDisplayScalingMode: DisplayScalingMode = .standard
    @State private var selectedUpscalingAlgorithm: UpscalingAlgorithm = .metalFXSpatial
    @State private var lastSavedRetinaRegistry: Bool = false
    @State private var screenCaptureGranted: Bool = ScreenCapturePermission.isGranted
    @State private var isRequestingScreenCapture: Bool = false
    @State private var dpiConfig: Int = 96
    @State private var lastSavedDpiConfig: Int = 96
    @State private var lastSavedWinVersion: WinVersion?
    @State private var winVersionLoadingState: LoadingState = .loading
    @State private var buildVersionLoadingState: LoadingState = .loading
    @State private var displayScalingLoadingState: LoadingState = .loading
    @State private var dpiConfigLoadingState: LoadingState = .loading
    @State private var dpiSheetPresented: Bool = false
    @State private var showWinetricksSheet: Bool = false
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
                    TextField("config.buildVersion", value: $buildVersion, formatter: Self.buildVersionFormatter)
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
                SettingItemView(title: "config.displayScaling", loadingState: displayScalingLoadingState) {
                    Picker("config.displayScaling", selection: $displayScalingMode) {
                        Text("config.displayScaling.standard").tag(DisplayScalingMode.standard)
                        Text("config.displayScaling.nativeRetina").tag(DisplayScalingMode.nativeRetina)
                        Text("config.displayScaling.superResolution").tag(DisplayScalingMode.superResolution)
                    }
                    .onChange(of: displayScalingMode) { _, newValue in
                        guard displayScalingLoadingState == .success,
                              newValue != lastSavedDisplayScalingMode else { return }
                        let previousMode = lastSavedDisplayScalingMode
                        let previousAlgorithm = bottle.settings.upscalingAlgorithm
                        let targetAlgorithm = (newValue == .superResolution) ? selectedUpscalingAlgorithm : nil
                        let desiredRetina = newValue.requiresRetinaRegistry
                        lastSavedDisplayScalingMode = newValue
                        screenCaptureGranted = ScreenCapturePermission.isGranted

                        guard desiredRetina != lastSavedRetinaRegistry else {
                            bottle.settings.upscalingAlgorithm = targetAlgorithm
                            Wine.handleUpscalingAlgorithmChange(for: bottle)
                            return
                        }

                        // 从超分辨率切走时立即关闭覆层；切入超分辨率时先确保关闭 RetinaMode 注册表并重置 wineserver
                        if newValue != .superResolution {
                            bottle.settings.upscalingAlgorithm = nil
                            Wine.handleUpscalingAlgorithmChange(for: bottle)
                        }

                        Task(priority: .userInitiated) {
                            displayScalingLoadingState = .modifying
                            do {
                                try await Wine.changeRetinaMode(bottle: bottle, retinaMode: desiredRetina)
                                lastSavedRetinaRegistry = desiredRetina
                                bottle.settings.upscalingAlgorithm = targetAlgorithm
                                Wine.handleUpscalingAlgorithmChange(for: bottle)
                                displayScalingLoadingState = .success
                            } catch {
                                print("Failed to change display scaling mode: \(error)")
                                // 注册表更新失败时回滚界面与持久化状态，防止 Retina 与超分状态撕裂
                                lastSavedDisplayScalingMode = previousMode
                                displayScalingMode = previousMode
                                bottle.settings.upscalingAlgorithm = previousAlgorithm
                                Wine.handleUpscalingAlgorithmChange(for: bottle)
                                displayScalingLoadingState = .failed
                            }
                        }
                    }
                }
                if displayScalingMode == .superResolution {
                    Picker("config.upscalingAlgorithm", selection: $selectedUpscalingAlgorithm) {
                        Text("config.upscalingAlgorithm.metalFXSpatial").tag(UpscalingAlgorithm.metalFXSpatial)
                        Text("config.upscalingAlgorithm.anime4K").tag(UpscalingAlgorithm.anime4K)
                        Text("config.upscalingAlgorithm.acnet").tag(UpscalingAlgorithm.acnet)
                    }
                    .onChange(of: selectedUpscalingAlgorithm) { _, newValue in
                        guard displayScalingLoadingState == .success,
                              displayScalingMode == .superResolution,
                              bottle.settings.upscalingAlgorithm != newValue else { return }
                        bottle.settings.upscalingAlgorithm = newValue
                        Wine.handleUpscalingAlgorithmChange(for: bottle)
                    }
                    Toggle("config.upscalingHud", isOn: $bottle.settings.upscalingHud)
                        .onChange(of: bottle.settings.upscalingHud) { _, _ in
                            Wine.handleUpscalingHudChange(for: bottle)
                        }
                    VStack(alignment: .leading, spacing: 6) {
                        Text("config.displayScaling.upscaling.info")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if !screenCaptureGranted {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .symbolRenderingMode(.multicolor)
                                    .font(.subheadline)
                                Text("config.displayScaling.permission.warning")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .fixedSize(horizontal: false, vertical: true)
                                Spacer()
                                Button("config.displayScaling.permission.grant") {
                                    requestScreenCapturePermission()
                                }
                                .controlSize(.small)
                                .disabled(isRequestingScreenCapture)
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
                            isRetinaMode: displayScalingMode == .nativeRetina,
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
                Toggle(isOn: $bottle.settings.dxvkAsync) {
                    Text("config.dxvk.async")
                }
                Picker("config.dxvkHud", selection: $bottle.settings.dxvkHud) {
                    Text("config.dxvkHud.full").tag(DXVKHUD.full)
                    Text("config.dxvkHud.partial").tag(DXVKHUD.partial)
                    Text("config.dxvkHud.fps").tag(DXVKHUD.fps)
                    Text("config.dxvkHud.off").tag(DXVKHUD.off)
                }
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
        .formStyle(.grouped)
        .animation(.whiskyDefault, value: wineSectionExpanded)
        .animation(.whiskyDefault, value: dxvkSectionExpanded)
        .animation(.whiskyDefault, value: metalSectionExpanded)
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
                                await MainActor.run {
                                    _ = NSAlert.wineLaunchError(error, programName: url.lastPathComponent).runModal()
                                }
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
            lastSavedWinVersion = bottle.settings.windowsVersion
            winVersionLoadingState = .success

            loadBuildName()

            screenCaptureGranted = ScreenCapturePermission.isGranted
            Task(priority: .userInitiated) {
                do {
                    let loadedRetina = try await Wine.retinaMode(bottle: bottle)
                    if let savedAlgorithm = bottle.settings.upscalingAlgorithm {
                        selectedUpscalingAlgorithm = savedAlgorithm
                    }
                    let resolvedMode = DisplayScalingMode.resolve(
                        retinaMode: loadedRetina,
                        upscalingAlgorithm: bottle.settings.upscalingAlgorithm
                    )
                    lastSavedRetinaRegistry = loadedRetina
                    lastSavedDisplayScalingMode = resolvedMode
                    displayScalingMode = resolvedMode
                    displayScalingLoadingState = .success
                } catch {
                    print(error)
                    displayScalingLoadingState = .failed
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
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            screenCaptureGranted = ScreenCapturePermission.isGranted
        }
        .onReceive(NotificationCenter.default.publisher(for: .screenCapturePermissionDidUpdate)) { _ in
            screenCaptureGranted = ScreenCapturePermission.isGranted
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
    }

    @MainActor
    private func requestScreenCapturePermission() {
        if ScreenCapturePermission.isGranted {
            screenCaptureGranted = true
            return
        }
        // 已有未关闭的系统授权弹窗时直接提到前台，避免向 tccd 串行队列重复追加弹窗
        if ScreenCapturePermission.activateVisibleSystemPromptIfPresent() {
            return
        }
        // 同一进程内最多调用一次 CGRequestScreenCaptureAccess；若已请求过仍未授权，直接弹出引导框
        if ScreenCapturePermission.hasRequestedInCurrentProcess {
            showManualPermissionAlert()
            return
        }
        let beforeWindowIDs = ScreenCapturePermission.visibleExternalWindowIDs()
        let granted = ScreenCapturePermission.request()
        if granted || ScreenCapturePermission.isGranted {
            screenCaptureGranted = true
            return
        }
        guard !isRequestingScreenCapture else { return }
        isRequestingScreenCapture = true
        Task { @MainActor in
            defer { isRequestingScreenCapture = false }
            // 给 macOS 原生录屏授权弹窗留出弹出时间；若用户此前已拒绝，系统会静默忽略不弹窗
            try? await Task.sleep(for: .milliseconds(350))
            if ScreenCapturePermission.isGranted {
                screenCaptureGranted = true
                return
            }
            // 若系统原生弹窗已弹出（夺走焦点、匹配系统授权进程或新增外部高层浮窗），直接交由原生弹窗处理
            if !NSApp.isActive || ScreenCapturePermission.hasVisibleSystemPrompt(excludingWindowIDs: beforeWindowIDs) {
                return
            }
            showManualPermissionAlert()
        }
    }

    @MainActor
    private func showManualPermissionAlert() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = String(localized: "config.displayScaling.permission.alert.title")
        alert.informativeText = String(localized: "config.displayScaling.permission.alert.message")
        alert.addButton(withTitle: String(localized: "config.displayScaling.permission.alert.openSettings"))
        alert.addButton(withTitle: String(localized: "create.cancel"))
        if alert.runModal() == .alertFirstButtonReturn {
            ScreenCapturePermission.openSystemSettings()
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
    let isRetinaMode: Bool
    @Binding var presented: Bool
    @State var stagedChanges: Float
    @FocusState var textFocused: Bool

    init(dpiConfig: Binding<Int>, isRetinaMode: Bool, presented: Binding<Bool>) {
        self._dpiConfig = dpiConfig
        self.isRetinaMode = isRetinaMode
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
                case .success:
                    content()
                        .labelsHidden()
                case .failed:
                    Text("config.notAvailable")
                        .font(.caption).foregroundStyle(.red)
                        .multilineTextAlignment(.trailing)
                }
            }.animation(.default, value: loadingState)
        }
    }
}
