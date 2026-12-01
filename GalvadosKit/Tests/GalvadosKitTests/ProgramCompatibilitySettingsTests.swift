import Foundation
import Testing
@testable import GalvadosKit

struct ProgramCompatibilitySettingsTests {
    @Test func defaultsToOffAndPersistsOnlyForTheSelectedProgram() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let first = root.appending(path: "First/Launch.exe")
        let second = root.appending(path: "Second/Launch.exe")
        let oldSettings = root.appending(path: "Program Settings/Launch.exe.plist")
        try files.createDirectory(at: oldSettings.deletingLastPathComponent(), withIntermediateDirectories: false)
        let oldSettingsData = Data("existing settings".utf8)
        try oldSettingsData.write(to: oldSettings)

        #expect(!ProgramCompatibilitySettings.isEnabled(for: first, in: root))
        try ProgramCompatibilitySettings(isEnabled: true).save(for: first, in: root)
        #expect(ProgramCompatibilitySettings.isEnabled(for: first, in: root))
        #expect(!ProgramCompatibilitySettings.isEnabled(for: second, in: root))
        try ProgramCompatibilitySettings(isEnabled: false).save(for: first, in: root)
        #expect(!ProgramCompatibilitySettings.isEnabled(for: first, in: root))
        #expect(try Data(contentsOf: oldSettings) == oldSettingsData)
    }

    @Test func displayModesetRegistryPathKeepsSeparators() throws {
        let executable = URL(filePath: "/Games/Example Folder/LOVERS_CHS.EXE")
        let path = try #require(Wine.displayModesetRegistryPath(for: executable))

        #expect(path.section == #"Software\Wine\AppDefaults\lovers_chs.exe\X11 Driver"#)
        #expect(path.key == #"HKCU\Software\Wine\AppDefaults\lovers_chs.exe\X11 Driver"#)
    }

    @Test func displayModesetIsIndependentAndBackwardsCompatible() throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let game = root.appending(path: "Game.exe")

        try ProgramCompatibilitySettings(isEnabled: true).save(for: game, in: root)
        var settings = ProgramCompatibilitySettings.load(for: game, in: root)
        #expect(settings.isEnabled)
        #expect(settings.emulateModeset == nil)

        settings.isEnabled = false
        settings.emulateModeset = true
        settings.installGraphicsWrappers = true
        try settings.save(for: game, in: root)
        let reloaded = ProgramCompatibilitySettings.load(for: game, in: root)
        #expect(!reloaded.isEnabled)
        #expect(reloaded.emulateModeset == true)
        #expect(reloaded.installGraphicsWrappers == true)
        #expect(reloaded.installedGraphicsWrapperFiles == nil)
    }

    @Test func decodesMinimalLegacyCompatibilityPlist() throws {
        let legacyPlist = Data("""
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>isEnabled</key>
            <true/>
        </dict>
        </plist>
        """.utf8)
        let decoded = try PropertyListDecoder().decode(ProgramCompatibilitySettings.self, from: legacyPlist)
        #expect(decoded.isEnabled)
        #expect(decoded.emulateModeset == nil)
        #expect(decoded.installGraphicsWrappers == false)
        #expect(decoded.installedGraphicsWrapperFiles == nil)
    }
}
