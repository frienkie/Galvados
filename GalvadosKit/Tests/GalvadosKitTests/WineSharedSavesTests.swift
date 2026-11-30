import Foundation
import Testing
@testable import GalvadosKit

struct WineSharedSavesTests {
    @Test func wholeFoldersAndNewGameSubfoldersAreSharedAcrossBottles() throws {
        try withFixture { fixture in
            let first = try fixture.profile("first")
            let second = try fixture.profile("second")
            let docs = first.appending(path: "Documents/Save")
            try write("document", to: docs)
            try fixture.mapper("first").reconcile(phase: .prepare)
            let roaming = first.appending(path: "AppData/Roaming")
            try write("save", to: roaming.appending(path: "Example/Game/save.dat"))
            try write("cache", to: roaming.appending(path: "Example/GPUCache/cache.dat"))
            try write("system", to: roaming.appending(path: "Microsoft/Windows/system.dat"))
            try fixture.mapper("first").reconcile(phase: .finish)
            try fixture.mapper("second").reconcile(phase: .prepare)

            #expect(try SharedSaveFiles.kind(first.appending(path: "AppData")) == .directory)
            #expect(try SharedSaveFiles.kind(first.appending(path: "AppData/LocalLow")) == .link)
            #expect(try SharedSaveFiles.kind(roaming.appending(path: "Example/Game")) == .link)
            #expect(try SharedSaveFiles.kind(roaming.appending(path: "Example/GPUCache")) == .directory)
            #expect(try read(second.appending(path: "Documents/Save")) == "document")
            #expect(try read(second.appending(path: "AppData/Roaming/Example/Game/save.dat")) == "save")
            #expect(!exists(second.appending(path: "AppData/Roaming/Example/GPUCache")))
            #expect(!exists(second.appending(path: "AppData/Roaming/Microsoft")))
        }
    }

    @Test func migrationKeepsNewerFileAndBacksUpTheDisplacedCopy() throws {
        try withFixture { fixture in
            let profile = try fixture.profile("first")
            let local = profile.appending(path: "Documents/save.dat")
            let shared = fixture.settings.location(for: .documents).appending(path: "save.dat")
            let earlier = Date(timeIntervalSince1970: 1_000)
            try write("old shared", to: shared, date: earlier)
            try write("new local", to: local, date: earlier.addingTimeInterval(10))
            let tiedLocal = local.deletingLastPathComponent().appending(path: "equal.dat")
            let tiedShared = shared.deletingLastPathComponent().appending(path: "equal.dat")
            try write("local tie", to: tiedLocal, date: earlier)
            try write("shared tie", to: tiedShared, date: earlier)
            try fixture.mapper("first").reconcile(phase: .prepare)
            #expect(try read(local) == "new local")
            #expect(try read(tiedLocal) == "shared tie")
            let recovery = fixture.root.appending(path: "State/Recovery")
            let copies = try FileManager.default.contentsOfDirectory(at: recovery, includingPropertiesForKeys: nil)
            let backup = try #require(copies.first)
            #expect(try read(backup.appending(path: "save.dat")) == "old shared")
        }
    }

    @Test func legacyAppDataBecomesLocalWithoutChangingItsOldTarget() throws {
        try withFixture { fixture in
            let profile = try fixture.profile("first")
            let legacy = fixture.root.appending(path: "Legacy")
            let oldSave = legacy.appending(path: "Roaming/Game/save.dat")
            let oldTemp = legacy.appending(path: "Local/Temp/example.tmp")
            try write("legacy save", to: oldSave)
            try write("old temp", to: oldTemp)
            let appData = profile.appending(path: "AppData")
            try FileManager.default.createSymbolicLink(at: appData, withDestinationURL: legacy)
            try fixture.mapper("first", legacy: [legacy]).reconcile(phase: .prepare)
            #expect(try SharedSaveFiles.kind(appData) == .directory)
            #expect(try SharedSaveFiles.kind(appData.appending(path: "Roaming")) == .directory)
            #expect(try SharedSaveFiles.kind(appData.appending(path: "Roaming/Game")) == .link)
            #expect(try SharedSaveFiles.kind(appData.appending(path: "Local/Temp")) == .directory)
            #expect(try read(oldSave) == "legacy save")
            #expect(try read(oldTemp) == "old temp")
        }
    }

    @Test func programDataOptOutRestoresARealLocalDirectory() throws {
        try withFixture { fixture in
            _ = try fixture.profile("first")
            let app = fixture.bottle("first").appending(path: "drive_c/ProgramData/OldEngine")
            try write("program save", to: app.appending(path: "save.dat"))
            var enabled = fixture.settings
            enabled.sharesProgramData = true
            try fixture.mapper("first", settings: enabled).reconcile(phase: .prepare)
            #expect(try SharedSaveFiles.kind(app) == .link)
            try fixture.mapper("first").reconcile(phase: .prepare)
            #expect(try SharedSaveFiles.kind(app) == .directory)
            #expect(try read(app.appending(path: "save.dat")) == "program save")
        }
    }

    private struct Fixture {
        let root: URL

        var settings: SharedSaveSettings {
            var value = SharedSaveSettings()
            value.rootOverride = root.appending(path: "Shared")
            return value
        }

        func bottle(_ name: String) -> URL { root.appending(path: name) }

        func profile(_ name: String) throws -> URL {
            let path = bottle(name).appending(path: "drive_c/users/player")
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
            return path
        }

        func mapper(_ name: String, legacy: [URL] = [], settings override: SharedSaveSettings? = nil) -> WineSharedSaves {
            WineSharedSaves(bottle: SharedSaveSettings.canonical(bottle(name)), settings: override ?? settings,
                            state: root.appending(path: "State"), legacyRoots: legacy)
        }
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let fm = FileManager.default
        let root = SharedSaveSettings.canonical(fm.temporaryDirectory).appending(path: UUID().uuidString)
        try fm.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: root) }
        try body(Fixture(root: root))
    }

    private func write(_ value: String, to path: URL, date: Date? = nil) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: path.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(value.utf8).write(to: path)
        if let date { try fm.setAttributes([.modificationDate: date], ofItemAtPath: path.path) }
    }

    private func read(_ url: URL) throws -> String { try String(contentsOf: url, encoding: .utf8) }
    private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}
