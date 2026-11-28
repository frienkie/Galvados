//
//  Bottle+Extensions.swift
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
import GalvadosKit
import os.log

@MainActor
private enum BottleProgramScannerState {
    static var scanningURLs: Set<URL> = []
}

extension Bottle {
    func openCDrive() {
        NSWorkspace.shared.open(url.appending(path: "drive_c"))
    }

    func openTerminal() {
        let galvadosCmdURL = Bundle.main.url(forResource: "GalvadosCmd", withExtension: nil)
        if let galvadosCmdURL = galvadosCmdURL {
            let galvadosCmd = galvadosCmdURL.path(percentEncoded: false)
            let cmd = "eval \\\"$(\\\"\(galvadosCmd)\\\" shellenv \\\"\(settings.name)\\\")\\\""

            let script = """
            tell application "Terminal"
            activate
            do script "\(cmd)"
            end tell
            """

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
    }

    @discardableResult
    func getStartMenuPrograms() -> [Program] {
        let linkURLs = Self.scanStartMenuLinkURLs(in: url)
        return Self.resolveStartMenuLinks(linkURLs, bottle: self)
    }

    private nonisolated static func scanStartMenuLinkURLs(in bottleURL: URL) -> [URL] {
        let globalStartMenu = bottleURL
            .appending(path: "drive_c")
            .appending(path: "ProgramData")
            .appending(path: "Microsoft")
            .appending(path: "Windows")
            .appending(path: "Start Menu")

        let userStartMenu = bottleURL
            .appending(path: "drive_c")
            .appending(path: "users")
            .appending(path: "crossover")
            .appending(path: "AppData")
            .appending(path: "Roaming")
            .appending(path: "Microsoft")
            .appending(path: "Windows")
            .appending(path: "Start Menu")

        var linkURLs: [URL] = []
        for menuRoot in [globalStartMenu, userStartMenu] {
            let enumerator = FileManager.default.enumerator(
                at: menuRoot,
                includingPropertiesForKeys: [.isRegularFileKey],
                options: [.skipsHiddenFiles]
            )
            while let itemURL = enumerator?.nextObject() as? URL {
                if itemURL.pathExtension == "lnk" {
                    linkURLs.append(itemURL)
                }
            }
        }
        return linkURLs.sorted { $0.lastPathComponent.lowercased() < $1.lastPathComponent.lowercased() }
    }

    private static func resolveStartMenuLinks(_ linkURLs: [URL], bottle: Bottle) -> [Program] {
        var startMenuPrograms: [Program] = []
        let fileManager = FileManager.default
        for link in linkURLs {
            do {
                if let program = ShellLinkHeader.getProgram(
                    url: link,
                    handle: try FileHandle(forReadingFrom: link),
                    bottle: bottle
                ) {
                    // AppData/Roaming/Start Menu is shared across bottles: only ingest and
                    // clean up shortcuts whose target executable actually exists in this bottle.
                    guard fileManager.fileExists(atPath: program.url.path(percentEncoded: false)) else {
                        continue
                    }
                    if !startMenuPrograms.contains(where: { $0.url == program.url }) {
                        startMenuPrograms.append(program)
                        try fileManager.removeItem(at: link)
                    }
                }
            } catch {
                print(error)
            }
        }
        return startMenuPrograms
    }

    private nonisolated static func scanInstalledExecutableURLs(in bottleURL: URL, blocklist: Set<URL>) -> [URL] {
        let driveC = bottleURL.appending(path: "drive_c")
        var urls: [URL] = []
        for folderName in ["Program Files", "Program Files (x86)"] {
            let folderURL = driveC.appending(path: folderName)
            let enumerator = FileManager.default.enumerator(
                at: folderURL, includingPropertiesForKeys: [.isExecutableKey], options: [.skipsHiddenFiles]
            )
            while let exeURL = enumerator?.nextObject() as? URL {
                guard !exeURL.hasDirectoryPath && exeURL.pathExtension == "exe" else { continue }
                guard !blocklist.contains(exeURL) else { continue }
                urls.append(exeURL)
            }
        }
        return urls
    }

    func updateInstalledPrograms() {
        let existingByURL = Dictionary(
            self.programs.map { ($0.url, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        let blocklist = Set(settings.blocklist)
        let discoveredURLs = Self.scanInstalledExecutableURLs(in: url, blocklist: blocklist)
        var programs: [Program] = []
        var foundURLs: Set<URL> = []

        for exeURL in discoveredURLs {
            foundURLs.insert(exeURL)
            programs.append(existingByURL[exeURL] ?? Program(url: exeURL, bottle: self))
        }

        // Add missing programs from pins
        for pin in settings.pins {
            guard let pinURL = pin.url, !foundURLs.contains(pinURL) else { continue }
            foundURLs.insert(pinURL)
            programs.append(existingByURL[pinURL] ?? Program(url: pinURL, bottle: self))
        }

        self.programs = programs.sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    @MainActor
    func refreshProgramsInBackground(includeStartMenu: Bool = true) async {
        guard !BottleProgramScannerState.scanningURLs.contains(url) else { return }
        BottleProgramScannerState.scanningURLs.insert(url)
        defer { BottleProgramScannerState.scanningURLs.remove(url) }

        let bottleURL = self.url
        let blocklist = Set(self.settings.blocklist)
        let discoveredURLs = await Task.detached(priority: .utility) {
            Self.scanInstalledExecutableURLs(in: bottleURL, blocklist: blocklist)
        }.value

        let existingByURL = Dictionary(
            self.programs.map { ($0.url, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var programs: [Program] = []
        var foundURLs: Set<URL> = []
        for exeURL in discoveredURLs {
            foundURLs.insert(exeURL)
            programs.append(existingByURL[exeURL] ?? Program(url: exeURL, bottle: self))
        }
        for pin in settings.pins {
            guard let pinURL = pin.url, !foundURLs.contains(pinURL) else { continue }
            foundURLs.insert(pinURL)
            programs.append(existingByURL[pinURL] ?? Program(url: pinURL, bottle: self))
        }

        let sortedPrograms = programs.sorted { $0.name.lowercased() < $1.name.lowercased() }
        if Set(self.programs.map(\.url)) != Set(sortedPrograms.map(\.url)) {
            self.programs = sortedPrograms
        }

        guard includeStartMenu else { return }
        let linkURLs = await Task.detached(priority: .utility) {
            Self.scanStartMenuLinkURLs(in: bottleURL)
        }.value
        guard !linkURLs.isEmpty else { return }

        let startMenuPrograms = Self.resolveStartMenuLinks(linkURLs, bottle: self)
        for startMenuProgram in startMenuPrograms {
            for program in self.programs where
            program.url.path().caseInsensitiveCompare(startMenuProgram.url.path()) == .orderedSame {
                program.pinned = true
                if !settings.pins.contains(where: { $0.url == program.url }) {
                    settings.pins.append(PinnedProgram(
                        name: program.url.deletingPathExtension().lastPathComponent,
                        url: program.url
                    ))
                }
            }
        }
    }

    @MainActor
    func move(destination: URL) {
        do {
            if let bottle = BottleVM.shared.bottles.first(where: { $0.url == url }) {
                bottle.inFlight = true
                for index in 0..<bottle.settings.pins.count {
                    let pin = bottle.settings.pins[index]
                    if let url = pin.url {
                        bottle.settings.pins[index].url = url.updateParentBottle(old: url,
                                                                                 new: destination)
                    }
                }

                for index in 0..<bottle.settings.blocklist.count {
                    let blockedUrl = bottle.settings.blocklist[index]
                    bottle.settings.blocklist[index] = blockedUrl.updateParentBottle(old: url,
                                                                                     new: destination)
                }
            }
            try FileManager.default.moveItem(at: url, to: destination)
            if let path = BottleVM.shared.bottlesList.paths.firstIndex(of: url) {
                BottleVM.shared.bottlesList.paths[path] = destination
            }
            BottleVM.shared.loadBottles()
        } catch {
            print("Failed to move bottle")
        }
    }

    func exportAsArchive(destination: URL) {
        do {
            try Tar.tar(folder: url, toURL: destination)
        } catch {
            print("Failed to export bottle")
        }
    }

    @MainActor
    func remove(delete: Bool) {
        do {
            if let bottle = BottleVM.shared.bottles.first(where: { $0.url == url }) {
                bottle.inFlight = true
            }

            if delete {
                try FileManager.default.removeItem(at: url)
            }

            if let path = BottleVM.shared.bottlesList.paths.firstIndex(of: url) {
                BottleVM.shared.bottlesList.paths.remove(at: path)
            }
            BottleVM.shared.loadBottles()
        } catch {
            print("Failed to remove bottle")
        }
    }

    @MainActor
    func rename(newName: String) {
        settings.name = newName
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
