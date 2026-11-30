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

            try Data().write(to: directory.appending(path: "dxwrapper.dll"))
            try Data().write(to: directory.appending(path: "dxwrapper.ini"))
            #expect(!WineLegacyGraphicsCompatibility.discover(for: executable).contains(.dxWrapper))
            try Data().removeItem(at: directory.appending(path: "dgVoodoo.conf"))
            try Data().removeItem(at: directory.appending(path: "D3D8.DLL"))
            try Data().removeItem(at: directory.appending(path: "d3d9.dll"))
            try Data().write(to: directory.appending(path: "D3D8.DLL"))
            #expect(try WineLegacyGraphicsCompatibility.discover(for: executable).contains(.dxWrapper))
            #expect(try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable) == ["d3d8", "ddraw"])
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

    @Test func recommendsOnlyAnUnambiguousSupportedWrapper() {
        func recommend(_ machine: UInt16, _ imports: Set<String>, drawing: Bool = false) -> WineLegacyWrapperInstaller.Plan? {
            WineLegacyWrapperInstaller.recommendation(machine: machine, imports: imports, hasGDIDrawing: drawing)
        }
        #expect(recommend(0x014c, ["ddraw.dll"])?.wrapper == .cncDDraw)
        #expect(recommend(0x014c, ["d3d8.dll", "d3d9.dll"])?.wrapper == .dxWrapper)
        #expect(recommend(0x014c, ["d3d9.dll"])?.wrapper == .dxWrapper)
        #expect(recommend(0x8664, ["d3d9.dll"]) == nil)
        #expect(recommend(0x8664, ["d3d8.dll"]) == nil)
        #expect(recommend(0x014c, ["ddraw.dll", "d3d9.dll"]) == nil)
        #expect(recommend(0x014c, ["ddraw.dll", "d3dimm.dll"]) == nil)
        #expect(recommend(0x014c, ["gdi32.dll", "winmm.dll"]) == nil)
        #expect(recommend(0x014c, ["gdi32.dll", "winmm.dll"], drawing: true)?.target == .gdi)
        #expect(recommend(0x014c, ["gdi32.dll", "d3d11.dll"], drawing: true) == nil)
        #expect(recommend(0xaa64, ["d3d9.dll"]) == nil)
    }

    @Test func scansTheStaticPEImportTableRatherThanDLLStrings() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "game.exe")
        var bytes = Data(repeating: 0, count: 0x400)
        func put(_ value: UInt32, at offset: Int, count: Int = 4) {
            for index in 0..<count { bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8)) }
        }
        put(0x5a4d, at: 0, count: 2)
        put(0x80, at: 0x3c)
        put(0x4550, at: 0x80)
        put(0x014c, at: 0x84, count: 2)
        put(1, at: 0x86, count: 2)
        put(224, at: 0x94, count: 2)
        put(0x10b, at: 0x98, count: 2)
        put(16, at: 0x98 + 92)
        put(0x1000, at: 0x98 + 104)
        put(40, at: 0x98 + 108)
        let section = 0x98 + 224
        put(0x200, at: section + 8)
        put(0x1000, at: section + 12)
        put(0x200, at: section + 16)
        put(0x200, at: section + 20)
        put(0x1080, at: 0x200 + 12)
        bytes.replaceSubrange(0x280..<0x289, with: "DDRAW.dll".utf8)
        bytes.replaceSubrange(0x300..<0x308, with: "d3d9.dll".utf8)
        try bytes.write(to: executable)

        let verdict = try await WineLegacyWrapperInstaller.scan(executable: executable, overrides: nil)
        guard case .install(let plan) = verdict else {
            Issue.record("Expected a wrapper recommendation for the static import")
            return
        }
        #expect(plan.wrapper == .cncDDraw)
    }

    @Test func preservesUserOverridesAndUpdatesOnlyWrapperDefaults() {
        let defaults = "d3d9=b;d3d11=b;dxgi=b"
        #expect(WineWinMMBridge.applyingLocalWrappers(["d3d9"], to: defaults, explicit: nil)
            == "d3d11=b;dxgi=b;d3d9=n,b")
        let custom = #"*C:\Games\D3D9.dll=b,n;winmm=n,b"#
        #expect(WineWinMMBridge.applyingLocalWrappers(["d3d9"], to: defaults, explicit: custom)
            == "d3d11=b;dxgi=b")
        #expect(!WineWinMMBridge.allowsNativeFirst("d3d9", in: custom))
        #expect(WineWinMMBridge.allowsNativeFirst("d3d9", in: "D3D9.dll=n,b"))
    }

    @Test func publishesWithoutTouchingWinMMOrReplacingExistingWrapper() async throws {
        try withFixture { directory, executable in
            let winmm = directory.appending(path: "winmm.dll")
            let original = Data([1, 2, 3])
            try original.write(to: winmm)
            let files = [(name: "ddraw.ini", data: Data([4])), (name: "ddraw.dll", data: Data([5]))]
            let receipts = try WineLegacyWrapperInstaller.publish(files, in: directory)
            #expect(try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable) == ["ddraw"])
            #expect(throws: WineLegacyWrapperInstaller.Failure.self) {
                try WineLegacyWrapperInstaller.publish([("DDraw.DLL", Data([9]))], in: directory)
            }
            #expect(try Data(contentsOf: winmm) == original)
            #expect(try Data(contentsOf: directory.appending(path: "ddraw.dll")) == Data([5]))
            try await WineLegacyWrapperInstaller.removeManagedFiles(
                receipts, executable: executable, authorizedDirectory: directory
            )
            #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "ddraw.dll").path))
            #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "ddraw.ini").path))
            #expect(try Data(contentsOf: winmm) == original)
        }
    }

    @Test func removesOnlyManagedFilesAndPreservesManualWrappers() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "game.exe")
        try Data().write(to: executable)
        try Data([8]).write(to: directory.appending(path: "d3d9.dll"))
        let receipts = try WineLegacyWrapperInstaller.publish(
            [(name: "ddraw.dll", data: Data([1])), (name: "ddraw.ini", data: Data([2]))], in: directory
        )
        try await WineLegacyWrapperInstaller.removeManagedFiles(
            receipts, executable: executable, authorizedDirectory: directory
        )
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "ddraw.dll").path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(path: "ddraw.ini").path))
        #expect(try Data(contentsOf: directory.appending(path: "d3d9.dll")) == Data([8]))
    }

    @Test func refusesToRemoveWrapperFilesChangedAfterInstallation() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "game.exe")
        try Data().write(to: executable)
        let files = [(name: "ddraw.dll", data: Data([1])), (name: "ddraw.ini", data: Data([2]))]
        let receipts = try WineLegacyWrapperInstaller.publish(files, in: directory)
        try Data([3]).write(to: directory.appending(path: "ddraw.dll"))
        await #expect(throws: WineLegacyWrapperInstaller.Failure.self) {
            try await WineLegacyWrapperInstaller.removeManagedFiles(
                receipts, executable: executable, authorizedDirectory: directory
            )
        }
        #expect(try Data(contentsOf: directory.appending(path: "ddraw.dll")) == Data([3]))
        #expect(try Data(contentsOf: directory.appending(path: "ddraw.ini")) == Data([2]))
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
