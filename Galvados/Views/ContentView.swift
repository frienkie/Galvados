//
//  ContentView.swift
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

import AppKit
import SwiftUI
import UniformTypeIdentifiers
import GalvadosKit
import SemanticVersion

/// 左边栏主功能导航区枚举，默认进入游戏库
enum SidebarSection: Hashable {
    case gameLibrary
    case containerSettings
}

struct ContentView: View {
    @AppStorage("selectedBottleURL") private var selectedBottleURL: URL?
    @AppStorage("showAllBottlesGames") private var showAllBottlesGames: Bool = false
    @EnvironmentObject var bottleVM: BottleVM
    @State private var showSetup: Bool = false

    @State private var selectedSection: SidebarSection = .gameLibrary
    @State private var selected: URL?
    @State private var settingsPath = NavigationPath()
    @State private var showBottleCreation: Bool = false
    @State private var bottlesLoaded: Bool = false
    @State private var newlyCreatedBottleURL: URL?
    @State private var openedFileURL: URL?
    @State private var triggerRefresh: Bool = false
    @State private var refreshAnimation: Angle = .degrees(0)

    @State private var bottleFilter = ""
    @State private var corruptRegistryBackupURL: URL?
    @State private var autoInstallWineUpdate = false

    var body: some View {
        NavigationSplitView {
            sidebar
        } detail: {
            detail
        }
        .alert(
            "bottle.creation.failed.title",
            isPresented: Binding(
                get: { bottleVM.bottleCreationAlert != nil },
                set: { if !$0 { bottleVM.bottleCreationAlert = nil } }
            ),
            presenting: bottleVM.bottleCreationAlert
        ) { alert in
            if alert.isRuntimeMissing {
                Button("bottle.creation.failed.runSetup") {
                    showSetup = true
                }
            }
            Button("bottle.creation.failed.copyDiagnostics") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(alert.diagnostics, forType: .string)
            }
            Button("open.logs") {
                GalvadosApp.openLogsFolder()
            }
            Button("button.ok", role: .cancel) {}
        } message: { alert in
            Text(alert.message)
        }
        .alert(
            "bottle.registry.corrupt.title",
            isPresented: Binding(
                get: { corruptRegistryBackupURL != nil },
                set: { if !$0 { corruptRegistryBackupURL = nil } }
            ),
            presenting: corruptRegistryBackupURL
        ) { _ in
            Button("button.ok", role: .cancel) {}
        } message: { url in
            Text(String(
                format: String(localized: "bottle.registry.corrupt.message"),
                url.prettyPath()
            ))
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button {
                    showBottleCreation.toggle()
                } label: {
                    Image(systemName: "plus")
                        .help("button.createBottle")
                }
                Button {
                    refreshAllBottles()
                } label: {
                    Image(systemName: "arrow.triangle.2.circlepath")
                        .help("button.refresh")
                        .rotationEffect(refreshAnimation)
                }
            }
        }
        .sheet(isPresented: $showBottleCreation) {
            BottleCreationView(newlyCreatedBottleURL: $newlyCreatedBottleURL)
        }
        .sheet(isPresented: $showSetup, onDismiss: {
            autoInstallWineUpdate = false
        }, content: {
            SetupView(showSetup: $showSetup, firstTime: false, autoInstallWine: autoInstallWineUpdate)
        })
        .sheet(item: $openedFileURL) { url in
            FileOpenView(fileURL: url,
                         currentBottle: selected,
                         bottles: bottleVM.bottles)
        }
        .onChange(of: selected) { _, newValue in
            selectedBottleURL = newValue
            settingsPath = NavigationPath()
            if let newValue,
               let newBottle = bottleVM.bottles.first(where: { $0.url == newValue && $0.isAvailable }) {
                Wine.prewarmBottle(newBottle)
            }
        }
        .onChange(of: bottleVM.bottles) { _, newBottles in
            ensureValidSelection(in: newBottles)
        }
        .handlesExternalEvents(preferring: [], allowing: ["*"])
        .onOpenURL { url in
            openedFileURL = url
        }
        .task {
            await initializeAppState()
        }
    }

    var sidebar: some View {
        ScrollViewReader { proxy in
            List {
                // 主导航区：仅保留 Game Library 与容器设置
                Section("sidebar.navigation") {
                    SidebarNavRow(
                        title: "sidebar.gameLibrary",
                        systemImage: "gamecontroller.fill",
                        isSelected: selectedSection == .gameLibrary
                    ) {
                        selectedSection = .gameLibrary
                    }
                    SidebarNavRow(
                        title: "sidebar.containerSettings",
                        systemImage: "gearshape.fill",
                        isSelected: selectedSection == .containerSettings
                    ) {
                        selectedSection = .containerSettings
                    }
                }

                // 容器选择区
                Section("sidebar.containers") {
                    ForEach(filteredBottles) { bottle in
                        Group {
                            if bottle.inFlight {
                                HStack {
                                    Text(bottle.settings.name)
                                    Spacer()
                                    ProgressView().controlSize(.small)
                                }
                                .opacity(0.5)
                            } else {
                                BottleListEntry(
                                    bottle: bottle,
                                    selected: $selected,
                                    refresh: $triggerRefresh,
                                    isSelected: selected == bottle.url
                                )
                            }
                        }
                        .id(bottle.url)
                    }
                }
            }
            .animation(.default, value: bottleVM.bottles)
            .animation(.default, value: bottleFilter)
            .listStyle(.sidebar)
            .searchable(text: $bottleFilter, placement: .sidebar)
            .onChange(of: newlyCreatedBottleURL) { _, url in
                selectNewlyCreatedBottleIfReady(url, proxy: proxy)
            }
            .onChange(of: bottleVM.bottles) { _, _ in
                selectNewlyCreatedBottleIfReady(newlyCreatedBottleURL, proxy: proxy)
            }
        }
    }

    @ViewBuilder
    var detail: some View {
        if let activeBottle = currentBottle {
            switch selectedSection {
            case .gameLibrary:
                BottleView(bottle: activeBottle, showAllBottles: $showAllBottlesGames)
                    .disabled(activeBottle.inFlight)
            case .containerSettings:
                NavigationStack(path: $settingsPath) {
                    ConfigView(bottle: activeBottle)
                        .disabled(activeBottle.inFlight)
                        .navigationDestination(for: BottleStage.self) { stage in
                            switch stage {
                            case .programs:
                                ProgramsView(bottle: activeBottle, path: $settingsPath)
                            }
                        }
                        .navigationDestination(for: Program.self) { program in
                            ProgramView(program: program)
                        }
                }
                .id(activeBottle.url)
            }
        } else if (bottleVM.bottles.isEmpty || bottleVM.countActive() == 0) && bottlesLoaded {
            VStack(spacing: 12) {
                Text("main.createFirst")
                Button {
                    showBottleCreation.toggle()
                } label: {
                    HStack {
                        Image(systemName: "plus")
                        Text("button.createBottle")
                    }
                    .padding(6)
                }
                .buttonStyle(.borderedProminent)
                .tint(.accentColor)
            }
        }
    }

    private var currentBottle: Bottle? {
        if let selected, let found = bottleVM.bottles.first(where: { $0.url == selected }) {
            return found
        }
        return bottleVM.bottles.first(where: { $0.isAvailable }) ?? bottleVM.bottles.first
    }

    var filteredBottles: [Bottle] {
        if bottleFilter.isEmpty {
            return bottleVM.bottles.sorted()
        }
        return bottleVM.bottles
            .filter { $0.settings.name.localizedCaseInsensitiveContains(bottleFilter) }
            .sorted()
    }

    private func refreshAllBottles() {
        bottleVM.loadBottles()
        let available = bottleVM.bottles.filter(\.isAvailable)
        Task { @MainActor in
            for bottle in available {
                await bottle.refreshProgramsInBackground(includeStartMenu: true)
            }
        }
        triggerRefresh.toggle()
        withAnimation(.default) {
            refreshAnimation = .degrees(360)
        } completion: {
            refreshAnimation = .degrees(0)
        }
    }

    private func selectNewlyCreatedBottleIfReady(_ url: URL?, proxy: ScrollViewProxy) {
        guard let url, bottleVM.bottles.contains(where: { $0.url == url }) else {
            return
        }
        selected = url
        newlyCreatedBottleURL = nil
        withAnimation {
            proxy.scrollTo(url, anchor: .center)
        }
    }

    private func ensureValidSelection(in bottles: [Bottle]) {
        guard !bottles.isEmpty else {
            selected = nil
            return
        }
        if let selected, bottles.contains(where: { $0.url == selected }) {
            return
        }
        selected = bottles.first(where: { $0.isAvailable })?.url ?? bottles[0].url
    }

    private func initializeAppState() async {
        bottleVM.loadBottles()
        bottlesLoaded = true
        corruptRegistryBackupURL = bottleVM.bottlesList.corruptRegistryBackupURL

        if !bottleVM.bottles.isEmpty || bottleVM.countActive() != 0 {
            if let bottle = bottleVM.bottles.first(where: { $0.url == selectedBottleURL && $0.isAvailable }) {
                selected = bottle.url
            } else {
                selected = bottleVM.bottles.first(where: { $0.isAvailable })?.url ?? bottleVM.bottles[0].url
            }
        }

        if !WhiskyWineInstaller.isWhiskyWineInstalled() {
            showSetup = true
        } else {
            if let activeBottle = currentBottle, activeBottle.isAvailable {
                Wine.prewarmBottle(activeBottle)
            }
            if !GalvadosApp.hasRunStartupChecks {
                GalvadosApp.hasRunStartupChecks = true
                GalvadosApp.updateGPTKPayloadIfNeeded(bottleURLs: bottleVM.bottles.map(\.url))
                let bottlesToScan = bottleVM.bottles.filter(\.isAvailable)
                let allBottleURLs = bottlesToScan.map(\.url)
                Task.detached(priority: .utility) {
                    for bottleURL in allBottleURLs {
                        WineBottleProvisioning.reconcileUserProfile(bottleURL: bottleURL)
                    }
                }
                Task { @MainActor in
                    for bottle in bottlesToScan {
                        await bottle.refreshProgramsInBackground(includeStartMenu: true)
                    }
                }
                let task = Task.detached(priority: .utility) {
                    return await WhiskyWineInstaller.shouldUpdateWhiskyWine()
                }
                let updateInfo = await task.value
                if updateInfo.0 {
                    autoInstallWineUpdate = true
                    showSetup = true
                }
            }
        }
    }
}

/// 左边栏顶部导航项行组件
private struct SidebarNavRow: View {
    let title: LocalizedStringKey
    let systemImage: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 18)
                Text(title)
                    .fontWeight(isSelected ? .semibold : .regular)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

#Preview {
    ContentView()
        .environmentObject(BottleVM.shared)
}
