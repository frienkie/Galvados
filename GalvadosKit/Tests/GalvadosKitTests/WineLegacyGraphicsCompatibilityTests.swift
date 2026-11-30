import Foundation
import Testing
@testable import GalvadosKit

struct WineLegacyGraphicsCompatibilityTests {
    @Test func detectsAndSelectsOnlyAvailableWrapperDLLs() throws {
        try withFixture { directory, executable in
            try Data().write(to: directory.appending(path: "ddraw.dll"))
            try Data().write(to: directory.appending(path: "ddraw.ini"))
            try Data().write(to: directory.appending(path: "D3D8.DLL"))
            try Data().write(to: directory.appending(path: "d3d9.dll"))

            #expect(try WineLegacyGraphicsCompatibility.discover(for: executable) == [.cncDDraw])
            #expect(try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable) == ["ddraw"])

            try Data().write(to: directory.appending(path: "dgVoodoo.conf"))
            #expect(try WineLegacyGraphicsCompatibility.discover(for: executable) == [.cncDDraw, .dgVoodoo2])
            #expect(try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable) == ["d3d8", "d3d9", "ddraw"])
        }
    }

    @Test func ignoresPartialInstallationsAndDirectoriesNamedLikeDLLs() throws {
        try withFixture { directory, executable in
            try Data().write(to: directory.appending(path: "ddraw.dll"))
            try FileManager.default.createDirectory(at: directory.appending(path: "d3d8.dll"), withIntermediateDirectories: false)
            #expect(try WineLegacyGraphicsCompatibility.discover(for: executable).isEmpty)
            #expect(try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable).isEmpty)
        }
    }

    @Test func doesNotFollowWrapperSymlinks() throws {
        try withFixture { directory, executable in
            let external = directory.deletingLastPathComponent().appending(path: UUID().uuidString)
            try Data().write(to: external)
            defer { try? FileManager.default.removeItem(at: external) }
            try FileManager.default.createSymbolicLink(at: directory.appending(path: "ddraw.dll"), withDestinationURL: external)
            try Data().write(to: directory.appending(path: "ddraw.ini"))
            #expect(try WineLegacyGraphicsCompatibility.discover(for: executable).isEmpty)
            #expect(try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable).isEmpty)
        }
    }

    private func withFixture(_ body: (URL, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "game.exe")
        try Data().write(to: executable)
        try body(directory, executable)
    }
}
