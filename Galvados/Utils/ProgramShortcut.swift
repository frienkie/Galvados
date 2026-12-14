//
//  ProgramShortcut.swift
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
import QuickLookThumbnailing
import GalvadosKit

class ProgramShortcut {
    public static func createShortcut(_ program: Program, app: URL, name: String) async {
        let contents = app.appending(path: "Contents")
        let macos = contents.appending(path: "MacOS")
        do {
            try FileManager.default.createDirectory(at: macos, withIntermediateDirectories: true)

            // First create shell script
            let script = """
            #!/bin/bash
            \(program.generateTerminalCommand())
            """
            let scriptUrl = macos.appending(path: "launch")
            try script.write(to: scriptUrl,
                             atomically: false,
                             encoding: .utf8)

            // Make shell script runable
            try FileManager.default.setAttributes([.posixPermissions: 0o777],
                                                  ofItemAtPath: scriptUrl.path(percentEncoded: false))

            // Create Info.plist (set category for Game mode)
            let escapedBundleName = name
                .replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
            let info = """
            <?xml version="1.0" encoding="UTF-8"?>
            <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
            <plist version="1.0">
            <dict>
                <key>CFBundleExecutable</key>
                <string>launch</string>
                <key>CFBundleName</key>
                <string>\(escapedBundleName)</string>
                <key>CFBundleSupportedPlatforms</key>
                <array>
                    <string>MacOSX</string>
                </array>
                <key>LSMinimumSystemVersion</key>
                <string>26.0</string>
                <key>LSApplicationCategoryType</key>
                <string>public.app-category.games</string>
            </dict>
            </plist>
            """
            try info.write(to: contents.appending(path: "Info")
                                       .appendingPathExtension("plist"),
                           atomically: false,
                           encoding: .utf8)

            // Set bundle icon using PE icon badged with Galvados's AppIcon,
            // falling back to QuickLook thumbnail or the Galvados AppIcon itself.
            if let shortcutIcon = await composeShortcutIcon(for: program.url) {
                await MainActor.run {
                    _ = NSWorkspace.shared.setIcon(
                        shortcutIcon,
                        forFile: app.path(percentEncoded: false),
                        options: NSWorkspace.IconCreationOptions()
                    )
                }
            }
            await MainActor.run {
                NSWorkspace.shared.activateFileViewerSelecting([app])
            }
        } catch {
            print(error)
        }
    }

    private static func composeShortcutIcon(for programURL: URL) async -> NSImage? {
        let peIcon = await Task.detached(priority: .utility) { () -> NSImage? in
            guard let icon = try? PEFile(url: programURL).bestIcon(), icon.isValid else {
                return nil
            }
            return icon
        }.value

        if let peIcon {
            return await MainActor.run {
                let size = NSSize(width: 512, height: 512)
                let composite = NSImage(size: size)
                composite.lockFocus()
                let iconScale = 0.9
                let badgeScale = 0.4
                let iconRect = NSRect(
                    x: (size.width - size.width * iconScale) / 2.0,
                    y: (size.height - size.height * iconScale) / 2.0,
                    width: size.width * iconScale,
                    height: size.height * iconScale
                )
                peIcon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                if let appBadge = NSApp.applicationIconImage {
                    let badgeRect = NSRect(
                        x: size.width - size.width * badgeScale,
                        y: 0,
                        width: size.width * badgeScale,
                        height: size.height * badgeScale
                    )
                    appBadge.draw(in: badgeRect, from: .zero, operation: .sourceOver, fraction: 1.0)
                }
                composite.unlockFocus()
                return composite
            }
        }

        let request = QLThumbnailGenerator.Request(
            fileAt: programURL,
            size: CGSize(width: 512, height: 512),
            scale: 2.0,
            representationTypes: .thumbnail
        )
        if let thumbnail = try? await QLThumbnailGenerator.shared.generateBestRepresentation(for: request) {
            return thumbnail.nsImage
        }
        return await NSApp.applicationIconImage
    }
}
