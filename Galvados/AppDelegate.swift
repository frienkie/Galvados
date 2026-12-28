//
//  AppDelegate.swift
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

import Foundation
import SwiftUI
import GalvadosKit

class AppDelegate: NSObject, NSApplicationDelegate {
    @AppStorage("hasShownMoveToApplicationsAlert") private var hasShownMoveToApplicationsAlert = false
    var openMainWindow: (() -> Void)?
    var hasDeletedOldLogs = false

    func application(_ application: NSApplication, open urls: [URL]) {
        // Test if automatic window tabbing is enabled
        // as it is disabled when ContentView appears
        if NSWindow.allowsAutomaticWindowTabbing, let url = urls.first {
            // Reopen the file after Whisky has been opened
            // so that the `onOpenURL` handler is actually called
            NSWorkspace.shared.open(url)
        }
        let hasVisibleMainWindow = application.windows.contains {
            $0.isVisible && $0.identifier?.rawValue.contains(GalvadosApp.mainWindowID) == true
        }
        if !hasVisibleMainWindow {
            openMainWindow?()
            application.activate(ignoringOtherApps: true)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // 仅 GUI 主应用启用超分辨率覆层窗口支持，CLI 工具保持无头模式
        WineWindowUpscaler.shared.enableHostSupport()
        Task { @MainActor in
            self.removeEmptyHelpMenu()
        }
        if !hasShownMoveToApplicationsAlert && !AppDelegate.insideAppsFolder {
            DispatchQueue.main.asyncAfter(deadline: .now()) {
                NSApp.activate(ignoringOtherApps: true)
                self.showAlertOnFirstLaunch()
                self.hasShownMoveToApplicationsAlert = true
            }
        }
    }

    @MainActor
    func removeEmptyHelpMenu() {
        guard let mainMenu = NSApp.mainMenu else { return }
        if let helpMenu = NSApp.helpMenu,
           let helpItem = mainMenu.items.first(where: { $0.submenu === helpMenu }) {
            mainMenu.removeItem(helpItem)
        } else {
            let knownHelpTitles: Set<String> = [
                "Help", "帮助", "輔助說明", "ヘルプ", "도움말", "Aide", "Hilfe", "Ayuda"
            ]
            for item in mainMenu.items.reversed() {
                if item.submenu?.identifier == NSUserInterfaceItemIdentifier("Help")
                    || knownHelpTitles.contains(item.title) {
                    mainMenu.removeItem(item)
                }
            }
        }
        NSApp.helpMenu = nil
    }

    func applicationWillTerminate(_ notification: Notification) {
        WineWindowUpscaler.shared.stopAll()
        // 退出 Galvados 时无条件同步终止所有容器与运行时残留的 Wine 进程
        Wine.terminateAllSynchronously(bottles: BottleVM.shared.bottles)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // 点击窗口红叉后保留应用在 Dock 栏，仅右键 Dock 退出或 Command+Q 才真正终止
        return false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            if let miniaturized = sender.windows.first(where: {
                $0.isMiniaturized && $0.identifier?.rawValue.contains(GalvadosApp.mainWindowID) == true
            }) {
                miniaturized.deminiaturize(nil)
                miniaturized.makeKeyAndOrderFront(nil)
                sender.activate(ignoringOtherApps: true)
                return false
            }
            if let openMainWindow {
                openMainWindow()
                sender.activate(ignoringOtherApps: true)
                return false
            }
        }
        return true
    }

    private static var appUrl: URL? {
        Bundle.main.resourceURL?.deletingLastPathComponent().deletingLastPathComponent()
    }

    private static let expectedUrl = URL(fileURLWithPath: "/Applications/Galvados.app")

    private static var insideAppsFolder: Bool {
        if let url = appUrl {
            return url.path.contains("Xcode") || url.path.contains(expectedUrl.path)
        }
        return false
    }

    @MainActor
    private func showAlertOnFirstLaunch() {
        let alert = NSAlert()
        alert.messageText = String(localized: "showAlertOnFirstLaunch.messageText")
        alert.informativeText = String(localized: "showAlertOnFirstLaunch.informativeText")
        alert.addButton(withTitle: String(localized: "showAlertOnFirstLaunch.button.moveToApplications"))
        alert.addButton(withTitle: String(localized: "showAlertOnFirstLaunch.button.dontMove"))

        let response = alert.runModal()

        if response == .alertFirstButtonReturn {
            let appURL = Bundle.main.bundleURL

            do {
                _ = try FileManager.default.replaceItemAt(AppDelegate.expectedUrl, withItemAt: appURL)
                NSWorkspace.shared.open(AppDelegate.expectedUrl)
            } catch {
                print("Failed to move the app: \(error)")
            }
        }
    }
}
