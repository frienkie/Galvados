//
//  Program+Extensions.swift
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
import AppKit
import os.log

extension Program {
    @MainActor public func run() {
        if NSEvent.modifierFlags.contains(.shift) {
            self.runInTerminal()
        } else {
            self.runInWine()
        }
    }

    func runInWine() {
        guard let launchGeneration = beginLaunchDebounce() else { return }

        let arguments = settings.arguments.split { $0.isWhitespace }.map(String.init)
        let environment = generateEnvironment()

        Task { @MainActor in
            self.isLaunching = true
        }

        Task.detached(priority: .userInitiated) {
            try? await Task.sleep(for: .milliseconds(2500))
            if self.endLaunchDebounce(generation: launchGeneration) {
                await MainActor.run {
                    self.isLaunching = false
                }
            }
        }

        Task.detached(priority: .userInitiated) {
            do {
                try await Wine.runProgram(
                    at: self.url, args: arguments, bottle: self.bottle, environment: environment
                )
                if self.endLaunchDebounce(generation: launchGeneration) {
                    await MainActor.run {
                        self.isLaunching = false
                    }
                }
            } catch {
                let didEnd = self.endLaunchDebounce(generation: launchGeneration)
                    await MainActor.run {
                        if didEnd {
                            self.isLaunching = false
                        }
                        self.showRunError(error)
                    }
                }
            }
        }

    public func generateTerminalCommand() -> String {
        return Wine.generateRunCommand(
            at: self.url, bottle: bottle, args: settings.arguments, environment: generateEnvironment()
        )
    }

    public func runInTerminal() {
        let script = generateTerminalCommand().terminalAppleScript

        Task.detached(priority: .userInitiated) {
            var error: NSDictionary?
            guard let appleScript = NSAppleScript(source: script) else { return }
            appleScript.executeAndReturnError(&error)

            if let error = error {
                Logger.wineKit.error("Failed to run terminal script \(error)")
                guard let description = error["NSAppleScriptErrorMessage"] as? String else { return }
                await self.showRunError(message: String(describing: description))
            }
        }
    }

    @MainActor private func showRunError(_ error: Error) {
        NSAlert.wineLaunchError(error, programName: self.url.lastPathComponent).runModal()
    }

    @MainActor private func showRunError(message: String) {
        let alert = NSAlert()
        alert.messageText = String(localized: "alert.message")
        alert.informativeText = String(localized: "alert.info")
            + " \(self.url.lastPathComponent): "
            + message
        alert.alertStyle = .critical
        alert.addButton(withTitle: String(localized: "button.ok"))
        alert.runModal()
    }
}

extension NSAlert {
    /// 统一构建程序启动报错弹窗，针对不同图形后端双开冲突显示独立提示
    @MainActor
    public static func wineLaunchError(_ error: Error, programName: String) -> NSAlert {
        let alert = NSAlert()
        if let launchError = error as? WineLaunchError, let title = launchError.alertTitle {
            alert.messageText = title
            alert.informativeText = launchError.localizedDescription
        } else {
            alert.messageText = String(localized: "alert.message")
            alert.informativeText = String(localized: "alert.info")
                + " \(programName): "
                + error.localizedDescription
        }
        alert.alertStyle = .critical
        alert.addButton(withTitle: String(localized: "button.ok"))
        return alert
    }
}
