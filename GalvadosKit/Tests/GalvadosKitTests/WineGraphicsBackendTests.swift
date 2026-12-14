import Foundation
import Testing
@testable import GalvadosKit

struct WineGraphicsBackendTests {
    @Test func recommendsBestBackendFromPEImportsAndDirectory() throws {
        try withFixture { _, gameDir, executable in
            try makeMinimalX86PE(importDLLs: ["d3d12.dll"]).write(to: executable)
            #expect(Wine.recommendGraphicsBackend(
                for: executable,
                d3dMetalAvailable: true,
                dxmtAvailable: true,
                dxvkAvailable: true
            ) == .d3dMetal)
            #expect(Wine.recommendGraphicsBackend(
                for: executable,
                d3dMetalAvailable: false,
                dxmtAvailable: true,
                dxvkAvailable: true
            ) == .dxmt)

            try makeMinimalX86PE(importDLLs: ["d3d11.dll", "dxgi.dll"]).write(to: executable)
            #expect(Wine.recommendGraphicsBackend(
                for: executable,
                d3dMetalAvailable: true,
                dxmtAvailable: true,
                dxvkAvailable: true
            ) == .dxmt)

            try makeMinimalX86PE(importDLLs: ["d3d9.dll"]).write(to: executable)
            #expect(Wine.recommendGraphicsBackend(
                for: executable,
                d3dMetalAvailable: true,
                dxmtAvailable: true,
                dxvkAvailable: true
            ) == .dxvk)

            try makeMinimalX86PE(importDLLs: ["ddraw.dll"]).write(to: executable)
            #expect(Wine.recommendGraphicsBackend(
                for: executable,
                d3dMetalAvailable: true,
                dxmtAvailable: true,
                dxvkAvailable: true
            ) == .wined3d)

            // 未知导入或纯剧本引擎默认兜底为 DXMT
            try makeMinimalX86PE(importDLLs: ["kernel32.dll"]).write(to: executable)
            #expect(Wine.recommendGraphicsBackend(
                for: executable,
                d3dMetalAvailable: true,
                dxmtAvailable: true,
                dxvkAvailable: true
            ) == .dxmt)

            // 同目录存在 libcef.dll 时优先使用 DXVK
            try Data([0]).write(to: gameDir.appending(path: "libcef.dll"))
            #expect(Wine.recommendGraphicsBackend(
                for: executable,
                d3dMetalAvailable: true,
                dxmtAvailable: true,
                dxvkAvailable: true
            ) == .dxvk)
        }
    }

    @Test func persistsProgramGraphicsBackendWhileRemainingBackwardsCompatible() throws {
        try withFixture { bottleURL, _, executable in
            // 未写入字段的旧配置应回退为 nil（对应 UI 上的 .auto）
            let legacy = ProgramCompatibilitySettings(isEnabled: true, emulateModeset: true)
            try legacy.save(for: executable, in: bottleURL)
            let decodedLegacy = ProgramCompatibilitySettings.load(for: executable, in: bottleURL)
            #expect(decodedLegacy.isEnabled)
            #expect(decodedLegacy.emulateModeset == true)
            #expect(decodedLegacy.graphicsBackend == nil)

            var updated = decodedLegacy
            updated.graphicsBackend = .dxvk
            try updated.save(for: executable, in: bottleURL)
            let reloaded = ProgramCompatibilitySettings.load(for: executable, in: bottleURL)
            #expect(reloaded.graphicsBackend == .dxvk)
        }
    }

    @Test func rejectsConflictingActiveBackendsInSameBottleAndAllowsSameOrSequentialLaunches() throws {
        try withFixture { bottleURL, _, _ in
            try Wine.acquireActiveProgramSession(for: bottleURL, backend: .dxmt)
            defer { Wine.endActiveProgram(for: bottleURL) }

            // 同后端允许双开
            try Wine.acquireActiveProgramSession(for: bottleURL, backend: .dxmt)
            defer { Wine.endActiveProgram(for: bottleURL) }

            // 同容器不同后端应直接报错并阻止启动
            do {
                try Wine.acquireActiveProgramSession(for: bottleURL, backend: .dxvk)
                Issue.record("Expected WineLaunchError.conflictingActiveBackend to be thrown")
            } catch let error as WineLaunchError {
                guard case let .conflictingActiveBackend(active, requested) = error else {
                    Issue.record("Unexpected WineLaunchError case: \(error)")
                    return
                }
                #expect(active == .dxmt)
                #expect(requested == .dxvk)
                #expect(error.alertTitle != nil)
            }
        }

        // 前一批游戏全部退出后，同容器可切换新后端启动
        try withFixture { bottleURL, _, _ in
            try Wine.acquireActiveProgramSession(for: bottleURL, backend: .dxmt)
            Wine.endActiveProgram(for: bottleURL)
            try Wine.acquireActiveProgramSession(for: bottleURL, backend: .dxvk)
            Wine.endActiveProgram(for: bottleURL)
        }
    }

    private func withFixture(_ body: (URL, URL, URL) throws -> Void) throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let bottleURL = root.appending(path: "Bottle")
        let gameDir = bottleURL.appending(path: "drive_c/Games/Example")
        try FileManager.default.createDirectory(at: gameDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = gameDir.appending(path: "Game.exe")
        try body(bottleURL, gameDir, executable)
    }

    private func makeMinimalX86PE(importDLLs: [String]) -> Data {
        var bytes = Data(repeating: 0, count: 0x4600)
        func put(_ value: UInt32, at offset: Int, count: Int = 4) {
            for index in 0..<count {
                bytes[offset + index] = UInt8(truncatingIfNeeded: value >> (index * 8))
            }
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
        put(UInt32((importDLLs.count + 1) * 20), at: 0x98 + 108)
        let section = 0x98 + 224
        put(0x4400, at: section + 8)
        put(0x1000, at: section + 12)
        put(0x4400, at: section + 16)
        put(0x200, at: section + 20)
        var stringCursor = 0x200 + (importDLLs.count + 1) * 20 + 0x20
        for (index, dll) in importDLLs.enumerated() {
            let nameRVA = UInt32(0x1000 + (stringCursor - 0x200))
            put(nameRVA, at: 0x200 + index * 20 + 12)
            let utf8 = Array(dll.utf8)
            bytes.replaceSubrange(stringCursor..<(stringCursor + utf8.count), with: utf8)
            stringCursor += utf8.count + 1
        }
        return bytes
    }
}
