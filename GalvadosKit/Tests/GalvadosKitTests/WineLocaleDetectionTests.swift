import Foundation
import Testing
@testable import GalvadosKit

struct WineLocaleDetectionTests {
    @Test func selectsJapaneseLocaleWhenHookIniEnablesLEOrCP932() throws {
        try withGameDirectory { dir in
            let exe = dir.appending(path: "lovers_chs.exe")
            try Data().write(to: exe)
            let hookIni = """
            [GLOBAL]
            LE=1
            [FONT]
            CHARSET=128
            [UIREPLACE]
            READCP=932
            """
            try Data(hookIni.utf8).write(to: dir.appending(path: "hook.ini"))

            let detected = WineBottleProvisioning.detectExecutableLocale(for: exe)
            #expect(detected == Locales.japanese.localeIdentifier)
        }
    }

    @Test func selectsJapaneseLocaleWhenLocaleEmulatorDLLExists() throws {
        try withGameDirectory { dir in
            let exe = dir.appending(path: "game_chs.exe")
            try Data().write(to: exe)
            try Data([0]).write(to: dir.appending(path: "LocaleEmulator.dll"))

            let detected = WineBottleProvisioning.detectExecutableLocale(for: exe)
            #expect(detected == Locales.japanese.localeIdentifier)
        }
    }

    @Test func selectsJapaneseLocaleWhenUIFConfigSpoofsShiftJISCharset() throws {
        try withGameDirectory { dir in
            let exe = dir.appending(path: "game_chs.exe")
            try Data().write(to: exe)
            let config = """
            {
              "injector": { "enable": true },
              "font_manager": {
                "spoof_enumeration": { "enable": true, "spoof_charset": 128 }
              }
            }
            """
            try Data(config.utf8).write(to: dir.appending(path: "uif_config.json"))

            let detected = WineBottleProvisioning.detectExecutableLocale(for: exe)
            #expect(detected == Locales.japanese.localeIdentifier)
        }
    }

    @Test func prioritizesExecutableChineseMarkerInJapaneseNamedFolder() throws {
        try withGameDirectory(named: "日本語ゲーム") { dir in
            let exe = dir.appending(path: "SiglusEngineCN.exe")
            try Data().write(to: exe)
            try Data([0]).write(to: dir.appending(path: "winmm.dll"))

            let detected = WineBottleProvisioning.detectExecutableLocale(for: exe)
            #expect(detected == Locales.chineseSimplified.localeIdentifier)
        }
    }

    @Test func explicitJapanesePatchOverridesExecutableChineseMarker() throws {
        try withGameDirectory(named: "日本語ゲーム") { dir in
            let exe = dir.appending(path: "SiglusEngineCN.exe")
            try Data().write(to: exe)
            let hookIni = """
            [GLOBAL]
            LE=1
            [UIREPLACE]
            READCP=932
            """
            try Data(hookIni.utf8).write(to: dir.appending(path: "hook.ini"))

            let detected = WineBottleProvisioning.detectExecutableLocale(for: exe)
            #expect(detected == Locales.japanese.localeIdentifier)
        }
    }

    @Test func keepsSimplifiedChineseLocaleWithoutJapaneseHookRequirements() throws {
        try withGameDirectory { dir in
            let exe = dir.appending(path: "game_chs.exe")
            try Data().write(to: exe)
            let hookIni = """
            [GLOBAL]
            LE=0
            [FONT]
            CHARSET=134
            [UIREPLACE]
            READCP=936
            """
            try Data(hookIni.utf8).write(to: dir.appending(path: "hook.ini"))

            let detected = WineBottleProvisioning.detectExecutableLocale(for: exe)
            #expect(detected == Locales.chineseSimplified.localeIdentifier)
        }
    }

    @Test func matchesOnlyProcessesUnderTargetWineRuntimeDirectory() {
        let lib = URL(filePath: "/Users/example/Library/Application Support/com.galvados.Galvados/Libraries")
        #expect(Wine.isRuntimeProcessPath(
            "/Users/example/Library/Application Support/com.galvados.Galvados/Libraries/Wine/bin/wineserver",
            under: lib
        ))
        #expect(Wine.isRuntimeProcessPath(
            "/Users/example/Library/Application Support/com.galvados.Galvados/Libraries/Wine/lib/wine/x86_64-unix/wine",
            under: lib
        ))
        #expect(!Wine.isRuntimeProcessPath("/opt/homebrew/bin/wineserver", under: lib))
        #expect(!Wine.isRuntimeProcessPath(
            "/Applications/CrossOver.app/Contents/SharedSupport/CrossOver/bin/wine",
            under: lib
        ))
        #expect(!Wine.isRuntimeProcessPath("", under: lib))
    }

    private func withGameDirectory(
        named name: String = UUID().uuidString,
        _ body: (URL) throws -> Void
    ) throws {
        WineBottleProvisioning.resetCaches()
        let dir = FileManager.default.temporaryDirectory.appending(path: "GalvadosLocale-\(UUID().uuidString)-\(name)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: dir) }
        try body(dir)
    }
}
