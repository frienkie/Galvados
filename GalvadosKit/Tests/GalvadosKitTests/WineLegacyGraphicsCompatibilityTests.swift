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
            #expect(try !WineLegacyGraphicsCompatibility.discover(for: executable).contains(.dxWrapper))
            try FileManager.default.removeItem(at: directory.appending(path: "dgVoodoo.conf"))
            #expect(try WineLegacyGraphicsCompatibility.discover(for: executable).contains(.dxWrapper))
            #expect(try WineLegacyGraphicsCompatibility.nativeDLLOverrides(for: executable) == ["d3d8", "d3d9", "ddraw"])
            try FileManager.default.removeItem(at: directory.appending(path: "d3d9.dll"))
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
        func recommend(_ machine: UInt16, _ imports: Set<String>) -> WineLegacyWrapperInstaller.Plan? {
            WineLegacyWrapperInstaller.recommendation(machine: machine, imports: imports)
        }
        #expect(recommend(0x014c, ["ddraw.dll"])?.wrapper == .cncDDraw)
        let d3d8And9 = recommend(0x014c, ["d3d8.dll", "d3d9.dll"])
        #expect(d3d8And9?.target == .direct3D8And9)
        #expect(d3d8And9?.wrapper == .dxWrapper)
        #expect(d3d8And9?.modules == ["d3d8", "d3d9"])
        #expect(recommend(0x014c, ["d3d9.dll"])?.wrapper == .dxWrapper)
        #expect(recommend(0x8664, ["d3d9.dll"]) == nil)
        #expect(recommend(0x8664, ["d3d8.dll"]) == nil)
        #expect(recommend(0x014c, ["ddraw.dll", "d3d9.dll"]) == nil)
        #expect(recommend(0x014c, ["ddraw.dll", "d3dimm.dll"]) == nil)
        #expect(recommend(0x014c, ["gdi32.dll", "winmm.dll"]) == nil)
        #expect(recommend(0x014c, ["gdi32.dll", "d3d11.dll"]) == nil)
        #expect(recommend(0xaa64, ["d3d9.dll"]) == nil)
    }

    @Test func scansTheStaticPEImportTableRatherThanDLLStrings() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "game.exe")
        var bytes = makeMinimalX86PE(importDLLs: ["DDRAW.dll"], importDirectorySize: 40, includeZeroTerminator: true)
        bytes.replaceSubrange(0x300..<0x308, with: "d3d9.dll".utf8)
        try bytes.write(to: executable)

        let verdict = try await WineLegacyWrapperInstaller.scan(executable: executable, overrides: nil)
        guard case .install(let plan) = verdict else {
            Issue.record("Expected a wrapper recommendation for the static import")
            return
        }
        #expect(plan.wrapper == .cncDDraw)
    }

    @Test func parsesLargeAndExactImportDirectorySizesAndLocalEngineDLLs() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        // 1. 兼容整个 .idata 节大小超过 512*20 字节但以全零描述符结尾的 PE
        let largeSizeExe = directory.appending(path: "large.exe")
        try makeMinimalX86PE(importDLLs: ["d3d9.dll"], importDirectorySize: 0x4000, includeZeroTerminator: true)
            .write(to: largeSizeExe)
        #expect(try await WineLegacyWrapperInstaller.scan(executable: largeSizeExe, overrides: nil)
            == .install(.init(target: .direct3D9)))

        // 2. 兼容 Size 仅包含非空描述符（不含末尾全零项）的 PE
        let exactSizeExe = directory.appending(path: "exact.exe")
        try makeMinimalX86PE(importDLLs: ["d3d8.dll"], importDirectorySize: 20, includeZeroTerminator: false)
            .write(to: exactSizeExe)
        #expect(try await WineLegacyWrapperInstaller.scan(executable: exactSizeExe, overrides: nil)
            == .install(.init(target: .direct3D8)))

        // 3. 主程序仅导入本地引擎 DLL 且无直接图形导入时，追踪直接导入的同目录本地 x86 DLL
        let launcherExe = directory.appending(path: "launcher.exe")
        let engineDLL = directory.appending(path: "engine.dll")
        try makeMinimalX86PE(importDLLs: ["engine.dll", "gdi32.dll"], importDirectorySize: 60, includeZeroTerminator: true)
            .write(to: launcherExe)
        try makeMinimalX86PE(importDLLs: ["ddraw.dll"], importDirectorySize: 40, includeZeroTerminator: true)
            .write(to: engineDLL)
        #expect(try await WineLegacyWrapperInstaller.scan(executable: launcherExe, overrides: nil)
            == .install(.init(target: .directDraw)))

        // 4. 纯 GDI 程序不再安装 cnc-ddraw
        let gdiOnlyExe = directory.appending(path: "gdi.exe")
        try makeMinimalX86PE(importDLLs: ["gdi32.dll", "user32.dll"], importDirectorySize: 60, includeZeroTerminator: true)
            .write(to: gdiOnlyExe)
        #expect(try await WineLegacyWrapperInstaller.scan(executable: gdiOnlyExe, overrides: nil) == .noMatch)
    }

    @Test func configuresCncDDrawAndDxWrapperINIForModernWindowedScaling() throws {
        let rawDDrawINI = [
            "; cnc-ddraw config",
            "[ddraw]",
            "width=0",
            "height=0",
            "fullscreen=false",
            "windowed=false",
            "maintas=false",
            "boxing=false"
        ].joined(separator: "\r\n")
        let patchedDDrawData = try WineLegacyWrapperInstaller.cncDDrawConfiguration(Data(rawDDrawINI.utf8))
        let patchedDDraw = try #require(String(data: patchedDDrawData, encoding: .utf8))
        #expect(patchedDDraw.contains("fullscreen=true\r\n"))
        #expect(patchedDDraw.contains("windowed=true\r\n"))
        #expect(patchedDDraw.contains("maintas=true\r\n"))
        #expect(patchedDDraw.contains("boxing=false"))

        #expect(throws: WineLegacyWrapperInstaller.Failure.self) {
            _ = try WineLegacyWrapperInstaller.cncDDrawConfiguration(Data("[other]\nfullscreen=false\n".utf8))
        }

        let rawDxWrapperINI = [
            "[Compatibility]",
            "D3d8to9                    = 0",
            "EnableD3d9Wrapper          = 0",
            "",
            "[d3d9]",
            "; FullscreenWindowMode     = 0 ; borderless mode"
        ].joined(separator: "\r\n")
        let patchedDx8And9Data = try WineLegacyWrapperInstaller.dxWrapperConfiguration(
            Data(rawDxWrapperINI.utf8), target: .direct3D8And9
        )
        let patchedDx8And9 = try #require(String(data: patchedDx8And9Data, encoding: .utf8))
        #expect(patchedDx8And9.contains("D3d8to9                    = 1"))
        #expect(patchedDx8And9.contains("EnableD3d9Wrapper          = 1"))
        #expect(patchedDx8And9.contains("\r\nFullscreenWindowMode       = 1 ; borderless mode"))

        let iniWithoutKey = "[Compatibility]\nD3d8to9                    = 0\nEnableD3d9Wrapper          = 0\n\n[d3d9]\n"
        let patchedDx9Data = try WineLegacyWrapperInstaller.dxWrapperConfiguration(
            Data(iniWithoutKey.utf8), target: .direct3D9
        )
        let patchedDx9 = try #require(String(data: patchedDx9Data, encoding: .utf8))
        #expect(patchedDx9.contains("D3d8to9                    = 0"))
        #expect(patchedDx9.contains("EnableD3d9Wrapper          = 1"))
        #expect(patchedDx9.contains("[d3d9]\nFullscreenWindowMode       = 1"))
    }

    @Test func detectsExistingWrapperFilesOnlyWhenPresent() throws {
        try withFixture { directory, executable in
            #expect(!WineLegacyWrapperInstaller.hasExistingWrapperFiles(beside: executable))
            try Data([1]).write(to: directory.appending(path: "DDRAW.DLL"))
            #expect(WineLegacyWrapperInstaller.hasExistingWrapperFiles(beside: executable))
        }
    }

    private func makeMinimalX86PE(
        importDLLs: [String],
        importDirectorySize: UInt32,
        includeZeroTerminator: Bool
    ) -> Data {
        var bytes = Data(repeating: 0, count: 0x4600)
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
        put(importDirectorySize, at: 0x98 + 108)
        let section = 0x98 + 224
        put(0x4400, at: section + 8)
        put(0x1000, at: section + 12)
        put(0x4400, at: section + 16)
        put(0x200, at: section + 20)
        var stringCursor = 0x200 + (importDLLs.count + (includeZeroTerminator ? 1 : 0)) * 20 + 0x20
        for (index, dll) in importDLLs.enumerated() {
            let nameRVA = UInt32(0x1000 + (stringCursor - 0x200))
            put(nameRVA, at: 0x200 + index * 20 + 12)
            let utf8 = Array(dll.utf8)
            bytes.replaceSubrange(stringCursor..<(stringCursor + utf8.count), with: utf8)
            stringCursor += utf8.count + 1
        }
        return bytes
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
        try await withAsyncFixture { directory, executable in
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
        let receipts = try WineLegacyWrapperInstaller.publish(
            [(name: "ddraw.dll", data: Data([1])), (name: "ddraw.ini", data: Data([2]))], in: directory
        )
        // 在受管包装器写入之后再写入手动包装器，避免被发布前冲突检查拒绝
        try Data([8]).write(to: directory.appending(path: "d3d9.dll"))
        try await WineLegacyWrapperInstaller.removeManagedFiles(
            receipts,
            executable: executable,
            authorizedDirectory: directory,
            lockDirectory: directory.appending(path: ".locks")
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
                receipts,
                executable: executable,
                authorizedDirectory: directory,
                lockDirectory: directory.appending(path: ".locks")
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

    private func withAsyncFixture(_ body: (URL, URL) async throws -> Void) async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let executable = directory.appending(path: "game.exe")
        try Data().write(to: executable)
        try await body(directory, executable)
    }
}
