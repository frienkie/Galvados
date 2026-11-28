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
    @AppStorage("killOnTerminate") var killOnTerminate = true
    @AppStorage("defaultBottleLocation") var defaultBottleLocation = BottleData.defaultBottleDir
    @State private var sharedAppDataLocation: URL = BottleData.sharedAppDataDir

    var body: some View {
        Form {
            Section("settings.general") {
                Toggle("settings.toggle.kill.on.terminate", isOn: $killOnTerminate)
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
                HStack(alignment: .top) {
                    VStack(alignment: .leading) {
                        Text("settings.sharedAppData.path")
                            .foregroundStyle(.primary)
                        Text(sharedAppDataLocation.prettyPath())
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .truncationMode(.middle)
                            .lineLimit(2)
                            .help(sharedAppDataLocation.prettyPath())
                    }
                    Spacer()
                    HStack(spacing: 8) {
                        Button("settings.sharedAppData.open") {
                            let target = sharedAppDataLocation
                            try? WineBottleProvisioning.ensureSharedAppDataDirectory(at: target)
                            NSWorkspace.shared.open(target)
                        }
                        Button("create.browse") {
                            let panel = NSOpenPanel()
                            panel.canChooseFiles = false
                            panel.canChooseDirectories = true
                            panel.allowsMultipleSelection = false
                            panel.canCreateDirectories = true
                            panel.directoryURL = sharedAppDataLocation.deletingLastPathComponent()
                            panel.begin { result in
                                guard result == .OK, let newURL = panel.urls.first else { return }
                                Task { @MainActor in
                                    let oldURL = sharedAppDataLocation
                                    guard newURL.standardizedFileURL != oldURL.standardizedFileURL else { return }
                                    sharedAppDataLocation = newURL
                                    GalvadosApp.killBottles()
                                    BottleVM.shared.bottlesList.sharedAppDataURL = newURL
                                    let bottleURLs = BottleVM.shared.bottles.filter(\.isAvailable).map(\.url)
                                    Task.detached(priority: .userInitiated) {
                                        WineBottleProvisioning.migrateAndRelinkAllBottles(
                                            bottleURLs: bottleURLs,
                                            from: oldURL,
                                            to: newURL
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }
            GPTKSettingsSection()
        }
        .formStyle(.grouped)
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: ViewWidth.medium)
    }
}

#Preview {
    SettingsView()
}
