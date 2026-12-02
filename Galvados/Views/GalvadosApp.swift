//
//  WhiskyApp.swift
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

@main
struct GalvadosApp: App {
    static let mainWindowID = "main"
    @MainActor static var hasRunStartupChecks = false

    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        Window(Text(verbatim: "Galvados"), id: Self.mainWindowID) {
            MainWindowHost(appDelegate: appDelegate)
        }
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .newItem) {
                Button("open.bottle") {
                    let panel = NSOpenPanel()
                    panel.canChooseFiles = false
                    panel.canChooseDirectories = true
                    panel.allowsMultipleSelection = false
                    panel.canCreateDirectories = false
                    panel.begin { result in
                        if result == .OK {
                            if let url = panel.urls.first {
                                let standardized = url.standardizedFileURL
                                let metadataURL = standardized
                                    .appending(path: "Metadata")
                                    .appendingPathExtension("plist")
                                if FileManager.default.fileExists(atPath: metadataURL.path(percentEncoded: false)) {
                                    _ = BottleVM.shared.bottlesList.registerBottlePath(standardized)
                                    BottleVM.shared.loadBottles()
                                }
                            }
                        }
                    }
                }
                .keyboardShortcut("I", modifiers: [.command])
            }
            CommandGroup(after: .importExport) {
                Button("open.logs") {
                    GalvadosApp.openLogsFolder()
                }
                .keyboardShortcut("L", modifiers: [.command])
                Button("kill.bottles") {
                    GalvadosApp.killBottles()
                }
                .keyboardShortcut("K", modifiers: [.command, .shift])
                Button("wine.clearShaderCaches") {
                    let bottles = BottleVM.shared.bottles
                    Task.detached(priority: .utility) {
                        await Wine.terminateAll(bottles: bottles)
                        GalvadosApp.wipeShaderCaches()
                    }
                }
            }
            CommandGroup(replacing: .help) {}
        }
        Settings {
            SettingsView()
        }
    }

    static func updateGPTKPayloadIfNeeded(bottleURLs: [URL]) {
        Task.detached(priority: .background) {
            try? await Task.sleep(for: .milliseconds(1500))
            GPTKImporter.verifyStoredPayload()
            GPTKImporter.deployStoredPayloadIfMissing()
            GPTKImporter.ensureMetalFXBridgeInstalled()
            GPTKImporter.ensureNVAPIBridgeInstalled()
            GPTKImporter.ensureVideoProcessorInstalled(bottles: bottleURLs)
        }
    }

    @MainActor
    static func killBottles() {
        let bottles = BottleVM.shared.bottles
        Task.detached(priority: .userInitiated) {
            await Wine.terminateAll(bottles: bottles)
        }
    }

    static func openLogsFolder() {
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: Wine.logsFolder.path)
    }

    nonisolated static func deleteOldLogs() {
        let pastDate = Date().addingTimeInterval(-7 * 24 * 60 * 60)

        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: Wine.logsFolder,
            includingPropertiesForKeys: [.creationDateKey]) else {
            return
        }

        let logs = urls.filter { url in
            url.pathExtension == "log"
        }

        let oldLogs = logs.filter { url in
            do {
                let resourceValues = try url.resourceValues(forKeys: [.creationDateKey])

                return resourceValues.creationDate ?? Date() < pastDate
            } catch {
                return false
            }
        }

        for log in oldLogs {
            do {
                try FileManager.default.removeItem(at: log)
            } catch {
                print("Failed to delete log: \(error)")
            }
        }
    }

    nonisolated static func wipeShaderCaches() {
        let getconf = Process()
        getconf.executableURL = URL(fileURLWithPath: "/usr/bin/getconf")
        getconf.arguments = ["DARWIN_USER_CACHE_DIR"]
        let pipe = Pipe()
        getconf.standardOutput = pipe
        do {
            try getconf.run()
        } catch {
            return
        }
        getconf.waitUntilExit()
        let getconfOutput = {() -> Data in
            do {
                return try pipe.fileHandleForReading.readToEnd() ?? Data()
            } catch {
                return Data()
            }
        }()
        guard let getconfOutputString = String(data: getconfOutput, encoding: .utf8) else {return}
        let d3dmPath = URL(fileURLWithPath: getconfOutputString.trimmingCharacters(in: .whitespacesAndNewlines))
            .appending(path: "d3dm").path
        do {
            try FileManager.default.removeItem(atPath: d3dmPath)
        } catch {
            return
        }
    }
}

private struct MainWindowHost: View {
    @Environment(\.openWindow) private var openWindow
    let appDelegate: AppDelegate

    var body: some View {
        ContentView()
            .frame(minWidth: ViewWidth.large, minHeight: 316)
            .environmentObject(BottleVM.shared)
            .onAppear {
                NSWindow.allowsAutomaticWindowTabbing = false
                appDelegate.removeEmptyHelpMenu()
                appDelegate.openMainWindow = {
                    openWindow(id: GalvadosApp.mainWindowID)
                }
                if !appDelegate.hasDeletedOldLogs {
                    appDelegate.hasDeletedOldLogs = true
                    Task.detached {
                        GalvadosApp.deleteOldLogs()
                    }
                }
            }
    }
}
