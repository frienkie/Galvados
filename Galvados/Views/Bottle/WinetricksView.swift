//
//  WinetricksView.swift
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
import GalvadosKit

struct WinetricksView: View {
    var bottle: Bottle
    @State private var winetricks: [WinetricksCategory]?
    @State private var selectedCategory: WinetricksCategories = .dlls
    @State private var selectedTricks = Set<UUID>()
    @State private var searchText: String = ""
    @State private var customCommand: String = ""
    @State private var displayedVerbs: [WinetricksVerb] = []
    @State private var hasExecutable: Bool = true
    @State private var isInstallingScript: Bool = false
    @State private var installErrorMessage: String?
    @Environment(\.dismiss) var dismiss

    private func updateDisplayedVerbs() {
        guard let winetricks else {
            displayedVerbs = []
            return
        }
        let trimmedQuery = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedQuery.isEmpty {
            displayedVerbs = winetricks.first(where: { $0.category == selectedCategory })?.verbs ?? []
        } else {
            displayedVerbs = winetricks.flatMap(\.verbs).filter {
                $0.name.localizedCaseInsensitiveContains(trimmedQuery)
                    || $0.description.localizedCaseInsensitiveContains(trimmedQuery)
            }
        }
    }

    private var selectedVerbNames: [String] {
        guard let winetricks, !selectedTricks.isEmpty else { return [] }
        return winetricks
            .flatMap(\.verbs)
            .filter { selectedTricks.contains($0.id) }
            .map(\.name)
    }

    private var customTokens: [String] {
        customCommand
            .split(whereSeparator: \.isWhitespace)
            .map(String.init)
    }

    private var verbsToRun: [String] {
        selectedVerbNames + customTokens
    }

    var body: some View {
        VStack(spacing: 12) {
            Text("winetricks.title")
                .font(.title)

            if !hasExecutable {
                WinetricksMissingScriptBanner(
                    hasExecutable: $hasExecutable,
                    isInstalling: $isInstallingScript,
                    installErrorMessage: $installErrorMessage
                )
            }

            if let winetricks = winetricks {
                HStack(spacing: 8) {
                    TextField("winetricks.search.prompt", text: $searchText)
                        .textFieldStyle(.roundedBorder)
                }

                if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Picker("", selection: $selectedCategory) {
                        ForEach(winetricks, id: \.category) { category in
                            let key = "winetricks.category.\(category.category.rawValue)"
                            Text(NSLocalizedString(key, comment: ""))
                                .tag(category.category)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .onChange(of: selectedCategory) {
                        selectedTricks.removeAll()
                    }
                }

                Table(displayedVerbs, selection: $selectedTricks) {
                    TableColumn("winetricks.table.name", value: \.name)
                        .width(min: 120, ideal: 160, max: 220)
                    TableColumn("winetricks.table.description", value: \.description)
                }

                TextField("winetricks.custom.placeholder", text: $customCommand)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .onSubmit {
                        runAndDismiss()
                    }
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("create.cancel") {
                                dismiss()
                            }
                        }
                        ToolbarItem(placement: .primaryAction) {
                            Button("button.run") {
                                runAndDismiss()
                            }
                            .buttonStyle(.borderedProminent)
                            .disabled((selectedTricks.isEmpty && customCommand.trimmedNonEmpty == nil) || isInstallingScript)
                        }
                    }
            } else {
                Spacer()
                ProgressView()
                    .progressViewStyle(.circular)
                    .controlSize(.large)
                Spacer()
            }
        }
        .padding()
        .onChange(of: selectedCategory) {
            updateDisplayedVerbs()
        }
        .onChange(of: searchText) {
            updateDisplayedVerbs()
        }
        .onAppear {
            Task.detached {
                let tricks = await Winetricks.parseVerbs()
                let scriptAvailable = Winetricks.resolveExecutableURL() != nil

                await MainActor.run {
                    if !tricks.contains(where: { $0.category == selectedCategory }),
                       let first = tricks.first?.category {
                        selectedCategory = first
                    }
                    hasExecutable = scriptAvailable
                    winetricks = tricks
                    updateDisplayedVerbs()
                }
            }
        }
        .frame(width: ViewWidth.large, height: 480)
    }

    private func runAndDismiss() {
        let targets = verbsToRun
        guard !targets.isEmpty, !isInstallingScript else { return }
        let targetBottle = bottle
        if hasExecutable {
            Task.detached {
                await Winetricks.runCommand(verbs: targets, bottle: targetBottle)
            }
            dismiss()
            return
        }
        // 未安装脚本时先在当前界面内完成下载与校验，成功后再执行指令
        Task {
            isInstallingScript = true
            installErrorMessage = nil
            do {
                _ = try await Winetricks.ensureInstalled()
                hasExecutable = true
                isInstallingScript = false
                Task.detached {
                    await Winetricks.runCommand(verbs: targets, bottle: targetBottle)
                }
                dismiss()
            } catch {
                installErrorMessage = error.localizedDescription
                isInstallingScript = false
            }
        }
    }
}

/// 提示缺失 Winetricks 并提供一键下载安装入口的共用横幅
private struct WinetricksMissingScriptBanner: View {
    @Binding var hasExecutable: Bool
    @Binding var isInstalling: Bool
    @Binding var installErrorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Label("winetricks.error.missingScript", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if isInstalling {
                    ProgressView("winetricks.installing")
                        .controlSize(.small)
                } else {
                    Button("winetricks.installButton") {
                        Task {
                            isInstalling = true
                            installErrorMessage = nil
                            do {
                                _ = try await Winetricks.ensureInstalled()
                                hasExecutable = true
                            } catch {
                                installErrorMessage = error.localizedDescription
                            }
                            isInstalling = false
                        }
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
            }
            if let installErrorMessage {
                Text(installErrorMessage)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
    }
}

/// 单游戏静态依赖扫描结果弹窗，允许用户按需勾选并一键安装推荐 Winetricks 组件
struct WinetricksDetectionSheet: View {
    let bottle: Bottle
    let programName: String
    let report: WinetricksDetectionReport

    @State private var selectedVerbs: Set<String>
    @State private var hasExecutable: Bool = true
    @State private var isInstallingScript: Bool = false
    @State private var installErrorMessage: String?
    @Environment(\.dismiss) private var dismiss

    init(bottle: Bottle, programName: String, report: WinetricksDetectionReport) {
        self.bottle = bottle
        self.programName = programName
        self.report = report
        let initialSelection = report.recommendations
            .filter { $0.confidence == .recommended && !$0.alreadyInstalled }
            .map(\.verb)
        self._selectedVerbs = State(initialValue: Set(initialSelection))
    }

    private var recommendedItems: [WinetricksRecommendation] {
        report.recommendations.filter { $0.confidence == .recommended }
    }

    private var optionalItems: [WinetricksRecommendation] {
        report.recommendations.filter { $0.confidence == .optional }
    }

    private var orderedSelectedVerbs: [String] {
        report.recommendations
            .map(\.verb)
            .filter { selectedVerbs.contains($0) }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if !hasExecutable {
                    WinetricksMissingScriptBanner(
                        hasExecutable: $hasExecutable,
                        isInstalling: $isInstallingScript,
                        installErrorMessage: $installErrorMessage
                    )
                    .padding(.horizontal, 16)
                    .padding(.top, 12)
                }

                if report.recommendations.isEmpty {
                    ContentUnavailableView("program.winetricks.empty", systemImage: "checkmark.circle")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    Form {
                        if !recommendedItems.isEmpty {
                            Section("program.winetricks.section.recommended") {
                                ForEach(recommendedItems) { item in
                                    recommendationRow(item)
                                }
                            }
                        }

                        if !optionalItems.isEmpty {
                            Section {
                                ForEach(optionalItems) { item in
                                    recommendationRow(item)
                                }
                            } header: {
                                Text("program.winetricks.section.optional")
                            } footer: {
                                Text("program.winetricks.section.optional.hint")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                    }
                    .formStyle(.grouped)
                }
            }
            .navigationTitle(Text("\(programName) - \(String(localized: "program.winetricks.sheet.title"))"))
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("create.cancel") {
                        dismiss()
                    }
                    .keyboardShortcut(.cancelAction)
                    .disabled(isInstallingScript)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button("winetricks.installSelected") {
                        installSelectedAndDismiss()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(orderedSelectedVerbs.isEmpty || isInstallingScript)
                }
            }
        }
        .frame(width: 540, height: 420)
        .task {
            hasExecutable = await Task.detached(priority: .utility) {
                Winetricks.resolveExecutableURL() != nil
            }.value
        }
    }

    private func installSelectedAndDismiss() {
        let verbs = orderedSelectedVerbs
        guard !verbs.isEmpty, !isInstallingScript else { return }
        let targetBottle = bottle
        if hasExecutable {
            Task.detached {
                await Winetricks.runCommand(verbs: verbs, bottle: targetBottle)
            }
            dismiss()
            return
        }
        Task {
            isInstallingScript = true
            installErrorMessage = nil
            do {
                _ = try await Winetricks.ensureInstalled()
                hasExecutable = true
                isInstallingScript = false
                Task.detached {
                    await Winetricks.runCommand(verbs: verbs, bottle: targetBottle)
                }
                dismiss()
            } catch {
                installErrorMessage = error.localizedDescription
                isInstallingScript = false
            }
        }
    }

    @ViewBuilder
    private func recommendationRow(_ item: WinetricksRecommendation) -> some View {
        Toggle(isOn: Binding(
            get: { selectedVerbs.contains(item.verb) },
            set: { isOn in
                if isOn {
                    selectedVerbs.insert(item.verb)
                } else {
                    selectedVerbs.remove(item.verb)
                }
            }
        )) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(item.verb)
                        .font(.system(.body, design: .monospaced).weight(.semibold))
                    if item.alreadyInstalled {
                        Text("winetricks.installed")
                            .font(.caption2.weight(.medium))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15), in: Capsule())
                            .foregroundStyle(.green)
                    }
                }
                if let desc = Winetricks.description(for: item.verb) {
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if !item.matchedIndicators.isEmpty {
                    Text(
                        String(
                            format: String(localized: "program.winetricks.matched"),
                            item.matchedIndicators.joined(separator: ", ")
                        )
                    )
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                }
            }
        }
        .toggleStyle(.checkbox)
    }
}
