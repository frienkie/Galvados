//
//  SettingsView.swift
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

struct SettingsView: View {
    @AppStorage("defaultBottleLocation") var defaultBottleLocation = BottleData.defaultBottleDir
    @AppStorage("forwardWineAudioToDefaultOutput") private var audioForwarding = false
    @State private var settings = SharedSaveSettings.load()
    @State private var saveError: LocalizedStringResource?

    var body: some View {
        Form {
            Section("settings.general") {
                Toggle("settings.audioForwarding", isOn: $audioForwarding)
                    .help("settings.audioForwarding.help")
                    .onChange(of: audioForwarding) { _, enabled in
                        if !enabled {
                            WineAudioForwarding.stop()
                        }
                    }
                ActionView(
                    text: "settings.path",
                    subtitle: defaultBottleLocation.prettyPath(),
                    actionName: "create.browse"
                ) {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = true
                    panel.directoryURL = BottleData.containerDir
                    panel.begin { result in
                        if result == .OK, let url = panel.urls.first {
                            defaultBottleLocation = url
                        }
                    }
                }
            }
            sharedSaveRootSection
            sharedSaveOverridesSection
            GPTKSettingsSection()
        }
        .formStyle(.grouped)
        .frame(width: ViewWidth.medium, height: 600)
        .alert("settings.sharedSaves.error", isPresented: .init(
            get: { saveError != nil },
            set: { if !$0 { saveError = nil } }
        ), presenting: saveError) { _ in
            Button("button.ok", role: .cancel) {}
        } message: { error in
            Text(error)
        }
    }

    private var sharedSaveRootSection: some View {
        Section {
            SharedSaveFolderRow(
                title: "settings.sharedSaves.root",
                location: settings.effectiveRoot,
                resetTitle: settings.rootOverride == nil ? nil : "settings.sharedSaves.useDefault"
            ) {
                chooseFolder(startingAt: settings.effectiveRoot) { url in
                    save { $0.rootOverride = url }
                }
            } reset: {
                save { $0.rootOverride = nil }
            }
        } header: {
            Text("settings.sharedSaves")
        } footer: {
            VStack(alignment: .leading, spacing: 6) {
                Text("settings.sharedSaves.root.help")
                Text("settings.sharedSaves.changes.help")
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var sharedSaveOverridesSection: some View {
        Section {
            ForEach(SharedSaveDirectory.allCases) { directory in
                if directory == .programData {
                    Toggle("settings.sharedSaves.programData.toggle", isOn: .init(
                        get: { settings.sharesProgramData },
                        set: { enabled in save { $0.sharesProgramData = enabled } }
                    ))
                    Text("settings.sharedSaves.programData.help")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                folderRow(for: directory)
            }
        } header: {
            Text("settings.sharedSaves.overrides")
        } footer: {
            Text("settings.sharedSaves.exclusions.help")
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private func folderRow(for directory: SharedSaveDirectory) -> some View {
        let location = settings.location(for: directory)
        return SharedSaveFolderRow(
            title: title(for: directory),
            location: location,
            resetTitle: settings.directoryOverrides[directory] == nil ? nil : "settings.sharedSaves.useRoot"
        ) {
            chooseFolder(startingAt: location) { url in
                save { $0.directoryOverrides[directory] = url }
            }
        } reset: {
            save { $0.directoryOverrides[directory] = nil }
        }
    }

    private func title(for directory: SharedSaveDirectory) -> LocalizedStringResource {
        switch directory {
        case .documents: .init("settings.sharedSaves.documents", defaultValue: "Documents")
        case .savedGames: .init("settings.sharedSaves.savedGames", defaultValue: "Saved Games")
        case .localLow: "settings.sharedSaves.localLow"
        case .roaming: "settings.sharedSaves.roaming"
        case .local: "settings.sharedSaves.local"
        case .programData: "settings.sharedSaves.programData"
        }
    }

    private func chooseFolder(startingAt location: URL, onSelection: @escaping (URL) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.canCreateDirectories = true
        panel.directoryURL = existingParent(of: location)

        let completion: (NSApplication.ModalResponse) -> Void = { result in
            guard result == .OK, let selection = panel.url?.standardizedFileURL else { return }
            onSelection(selection)
        }
        if let window = NSApp.keyWindow {
            panel.beginSheetModal(for: window, completionHandler: completion)
        } else {
            panel.begin(completionHandler: completion)
        }
    }

    private func existingParent(of location: URL) -> URL? {
        var candidate = location.standardizedFileURL
        while true {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: candidate.path(percentEncoded: false), isDirectory: &isDirectory),
               isDirectory.boolValue {
                return candidate
            }
            let parent = candidate.deletingLastPathComponent()
            guard parent != candidate else { return nil }
            candidate = parent
        }
    }

    private func save(_ change: (inout SharedSaveSettings) -> Void) {
        var updated = settings
        change(&updated)
        do {
            try updated.save()
            settings = updated
        } catch {
            saveError = message(for: error)
        }
    }

    private func message(for error: any Error) -> LocalizedStringResource {
        switch error as? SharedSaveError {
        case .gamesRunning: return "settings.sharedSaves.error.gamesRunning"
        case .overlappingFolders: return "settings.sharedSaves.error.overlap"
        case .invalidFolder: return "settings.sharedSaves.error.invalidFolder"
        default: return "settings.sharedSaves.error.generic"
        }
    }
}

private struct SharedSaveFolderRow: View {
    let title: LocalizedStringResource
    let location: URL
    let resetTitle: LocalizedStringKey?
    let browse: () -> Void
    let reset: () -> Void

    var body: some View {
        let path = location.prettyPath()
        HStack(alignment: .top, spacing: 10) {
            VStack(alignment: .leading) {
                Text(title)
                Text(path)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .truncationMode(.middle)
                    .lineLimit(2)
                    .help(path)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if let resetTitle {
                Button(resetTitle, action: reset)
                    .fixedSize()
                    .accessibilityLabel(Text("settings.sharedSaves.resetFor \(Text(title))"))
            }
            Button("create.browse", action: browse)
                .fixedSize()
                .accessibilityLabel(Text("settings.sharedSaves.browseFor \(Text(title))"))
        }
    }
}

#Preview {
    SettingsView()
}
