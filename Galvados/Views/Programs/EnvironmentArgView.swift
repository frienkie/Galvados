//
//  EnvironmentArgView.swift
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

enum KeySection {
    case key, value
}

enum Focusable: Hashable {
    case row(id: UUID, section: KeySection)
}

struct Key: Identifiable, Equatable {
    var id: UUID = UUID()
    var key: String
    var value: String
}

@MainActor
final class EnvironmentFlushHandle {
    var flush: (() -> Void)?
}

struct EnvironmentArgView: View {
    @ObservedObject var program: Program
    @Binding var isExpanded: Bool
    var flushHandle: EnvironmentFlushHandle?

    @FocusState var focus: Focusable?
    @State private var environmentKeys: [Key] = []
    @State private var movedToIllegalKey = false
    @State private var syncTask: Task<Void, Never>?

    var body: some View {
        Section(isExpanded: $isExpanded) {
            List($environmentKeys) { $key in
                KeyItem(
                    focus: _focus,
                    environmentKeys: $environmentKeys,
                    key: $key,
                    onSubmitValue: {
                        syncEnvironmentKeysNow()
                        advanceFocusAfterValueSubmit(from: key.id)
                    }
                )
            }
            .alternatingRowBackgrounds(.enabled)
            .onAppear {
                flushHandle?.flush = { syncEnvironmentKeysNow() }
                let keys = program.settings.environment.map { (key: String, value: String) in
                    Key(key: key, value: value)
                }
                environmentKeys = keys.sorted(by: { $0.key < $1.key })
            }
            .onChange(of: environmentKeys) {
                scheduleSyncEnvironmentKeys()
            }
            .onDisappear {
                syncEnvironmentKeysNow()
            }
        } header: {
            HStack {
                Text("program.env").frame(maxWidth: .infinity, alignment: .leading)
                    .multilineTextAlignment(.leading)
                Button("environment.add", systemImage: "plus") {
                    createNewKey()
                }
                .buttonStyle(.plain)
                .labelStyle(.titleAndIcon)
                .opacity(isExpanded ? 1 : 0)
            }
        }
        .onChange(of: focus) { oldValue, newValue in
            syncEnvironmentKeysNow()
            switch oldValue {
            case .row(let id, _):
                if let key = environmentKeys.first(where: { $0.id == id }) {
                    switch newValue {
                    case .row(let newId, _):
                        // 切换到其他行时清理空白变量名
                        if key.key.isEmpty && newId != id {
                            environmentKeys.removeAll(where: { $0.id == key.id })
                            focus = nil
                            return
                        }
                    case .none: break
                    }

                    // 出现重复变量名时将焦点拉回以便修改
                    if !key.key.isEmpty
                        && environmentKeys.contains(where: { $0.key == key.key && $0.id != key.id })
                        && !movedToIllegalKey {
                        movedToIllegalKey = true
                        focus = .row(id: key.id, section: .key)
                        return
                    }

                    movedToIllegalKey = false
                }
            case .none: break
            }
        }
        .animation(.default, value: environmentKeys)
    }

    private func scheduleSyncEnvironmentKeys() {
        syncTask?.cancel()
        syncTask = Task {
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            syncEnvironmentKeysNow()
        }
    }

    private func syncEnvironmentKeysNow() {
        syncTask?.cancel()
        syncTask = nil
        var updatedEnvironment: [String: String] = [:]
        for item in environmentKeys where !item.key.isEmpty {
            // 仅保留首个有效同名键，避免重复条目互相覆盖
            if updatedEnvironment[item.key] == nil {
                updatedEnvironment[item.key] = item.value
            }
        }
        if updatedEnvironment != program.settings.environment {
            program.settings.environment = updatedEnvironment
        }
    }

    private func advanceFocusAfterValueSubmit(from id: UUID) {
        guard var index = environmentKeys.firstIndex(where: { $0.id == id }) else {
            return
        }
        index += 1
        if index >= environmentKeys.endIndex {
            index = 0
        }
        focus = .row(id: environmentKeys[index].id, section: .key)
    }

    func createNewKey() {
        if let key = environmentKeys.first(where: { $0.key.isEmpty }) {
            focus = .row(id: key.id, section: .key)
            return
        }

        let key = Key(key: "", value: "")
        environmentKeys.append(key)
        focus = .row(id: key.id, section: .key)
    }
}

struct KeyItem: View {
    @FocusState var focus: Focusable?
    @Binding var environmentKeys: [Key]
    @Binding var key: Key
    var onSubmitValue: () -> Void
    @State var hovered: Bool = false

    var body: some View {
        HStack {
            TextField(String(), text: $key.key)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .frame(maxHeight: .infinity)
                .focused($focus, equals: .row(id: key.id, section: .key))
                .onChange(of: key.key) {
                    let trimmed = key.key.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed != key.key {
                        key.key = trimmed
                    }
                }
                .onSubmit {
                    // 按回车跳转到该行的变量值输入框
                    focus = .row(id: key.id, section: .value)
                }
            TextField(String(), text: $key.value)
                .textFieldStyle(.roundedBorder)
                .labelsHidden()
                .frame(maxHeight: .infinity)
                .focused($focus, equals: .row(id: key.id, section: .value))
                .onSubmit {
                    onSubmitValue()
                }
            Button {
                environmentKeys.removeAll(where: { $0.id == key.id })
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .help("environment.remove")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .opacity(hovered ? 1 : 0)
        }
        .padding(.vertical, 4)
        .onHover { hover in
            hovered = hover
        }
    }
}
