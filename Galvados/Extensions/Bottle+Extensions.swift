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
            // 使用单引号转义可执行路径与容器名称，避免空格或引号导致命令注入或断词
            let cmd = "eval \"$(\(galvadosCmd.shellSingleQuoted) shellenv \(settings.name.shellSingleQuoted))\""
            let script = cmd.terminalAppleScript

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

    private nonisolated static func resolveStartMenuLinkURLs(_ linkURLs: [URL], bottleURL: URL, bottle: Bottle) -> [URL] {
        var resolvedURLs: [URL] = []
        var seenURLs = Set<URL>()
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
                    if seenURLs.insert(program.url).inserted {
                        resolvedURLs.append(program.url)
                        try fileManager.removeItem(at: link)
                    }
                }
            } catch {
                print(error)
            }
        }
        return resolvedURLs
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

    @MainActor
    func refreshProgramsInBackground(includeStartMenu: Bool = true) async {
        guard !BottleProgramScannerState.scanningURLs.contains(url) else { return }
        BottleProgramScannerState.scanningURLs.insert(url)
        defer { BottleProgramScannerState.scanningURLs.remove(url) }

        let bottleURL = self.url
        let blocklist = Set(self.settings.blocklist)
        let pinURLs = self.settings.pins.compactMap(\.url)
        let pinnedSet = Set(pinURLs)
        let existingByURL = Dictionary(
            self.programs.map { ($0.url, $0) },
            uniquingKeysWith: { first, _ in first }
        )

        // 将目录扫描与新建 Program 的 plist/SHA256 磁盘读取全部放在后台完成，避免阻塞主线程
        let sortedPrograms = await Task.detached(priority: .utility) { [weak self] () -> [Program]? in
            guard let self else { return nil }
            let discoveredURLs = Self.scanInstalledExecutableURLs(in: bottleURL, blocklist: blocklist)
            var programs: [Program] = []
            var foundURLs: Set<URL> = []
            for exeURL in discoveredURLs {
                foundURLs.insert(exeURL)
                programs.append(existingByURL[exeURL] ?? Program(url: exeURL, bottle: self, pinned: pinnedSet.contains(exeURL)))
            }
            for pinURL in pinURLs where !foundURLs.contains(pinURL) {
                foundURLs.insert(pinURL)
                programs.append(existingByURL[pinURL] ?? Program(url: pinURL, bottle: self, pinned: true))
            }
            return programs.sorted { $0.name.lowercased() < $1.name.lowercased() }
        }.value

        if let sortedPrograms, Set(self.programs.map(\.url)) != Set(sortedPrograms.map(\.url)) {
            self.programs = sortedPrograms
        }

        guard includeStartMenu else { return }
        let startMenuTargetURLs = await Task.detached(priority: .utility) { [weak self] () -> [URL] in
            guard let self else { return [] }
            let linkURLs = Self.scanStartMenuLinkURLs(in: bottleURL)
            guard !linkURLs.isEmpty else { return [] }
            return Self.resolveStartMenuLinkURLs(linkURLs, bottleURL: bottleURL, bottle: self)
        }.value
        guard !startMenuTargetURLs.isEmpty else { return }

        var programsByLowerPath: [String: Program] = [:]
        programsByLowerPath.reserveCapacity(self.programs.count)
        for program in self.programs {
            programsByLowerPath[program.url.path().lowercased()] = program
        }
        var programsToPin: [Program] = []
        for targetURL in startMenuTargetURLs {
            if let program = programsByLowerPath[targetURL.path().lowercased()], !program.pinned {
                programsToPin.append(program)
            }
        }
        guard !programsToPin.isEmpty else { return }
        self.updateSettings { settings in
            var existingPins = Set(settings.pins.compactMap(\.url))
            for program in programsToPin where existingPins.insert(program.url).inserted {
                settings.pins.append(PinnedProgram(
                    name: program.name.replacingOccurrences(of: ".exe", with: ""),
                    url: program.url
                ))
            }
        }
        for program in programsToPin {
            program.pinned = true
        }
    }

    @MainActor
    func move(destination: URL, completion: (@MainActor (Bool) -> Void)? = nil) {
        let sourceURL = url
        guard destination != sourceURL else {
            completion?(true)
            return
        }

        let targetBottle = BottleVM.shared.bottles.first(where: { $0.url == sourceURL })
        targetBottle?.inFlight = true
        inFlight = true

        Task(priority: .userInitiated) {
            do {
                try await Task.detached(priority: .userInitiated) {
                    try FileManager.default.moveItem(at: sourceURL, to: destination)
                }.value

                // 仅在目录移动成功后更新 pin/blocklist，避免引用旧路径或写入已不存在的原目录
                var updatedSettings = settings
                for index in 0..<updatedSettings.pins.count {
                    let pin = updatedSettings.pins[index]
                    if let pinURL = pin.url {
                        updatedSettings.pins[index].url = pinURL.updateParentBottle(
                            old: sourceURL,
                            new: destination
                        )
                    }
                }
                for index in 0..<updatedSettings.blocklist.count {
                    let blockedUrl = updatedSettings.blocklist[index]
                    updatedSettings.blocklist[index] = blockedUrl.updateParentBottle(
                        old: sourceURL,
                        new: destination
                    )
                }

                let destinationMetadataURL = destination
                    .appending(path: "Metadata")
                    .appendingPathExtension("plist")
                try updatedSettings.encode(to: destinationMetadataURL)

                if let path = BottleVM.shared.bottlesList.paths.firstIndex(of: sourceURL) {
                    BottleVM.shared.bottlesList.paths[path] = destination
                }
                BottleVM.shared.loadBottles()
                completion?(true)
            } catch {
                targetBottle?.inFlight = false
                inFlight = false
                showRunError(message: error.localizedDescription)
                completion?(false)
            }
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
        let sourceURL = url
        let targetBottle = BottleVM.shared.bottles.first(where: { $0.url == sourceURL })
        targetBottle?.inFlight = true
        inFlight = true

        Task(priority: .userInitiated) {
            do {
                if delete {
                    try await Task.detached(priority: .userInitiated) {
                        try FileManager.default.removeItem(at: sourceURL)
                    }.value
                }

                if let path = BottleVM.shared.bottlesList.paths.firstIndex(of: sourceURL) {
                    BottleVM.shared.bottlesList.paths.remove(at: path)
                }
                BottleVM.shared.loadBottles()
            } catch {
                targetBottle?.inFlight = false
                inFlight = false
                showRunError(message: error.localizedDescription)
            }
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
