import Foundation
import Testing
@testable import GalvadosKit

struct WineWinetricksDetectorTests {
    @Test func detectsRuntimeAndOptionalMediaDependenciesFromPEAndDirectory() throws {
        try withFixture { bottleURL, gameDir, executable in
            try makeMinimalX86PE(importDLLs: ["MSVCP140.dll", "d3dx9_43.dll", "quartz.dll"])
                .write(to: executable)

            let report = WineWinetricksDetector.inspect(executable: executable, bottleURL: bottleURL)
            #expect(report.scannedFilesCount == 1)

            let vcrun = try #require(report.recommendations.first { $0.verb == "vcrun2022" })
            #expect(vcrun.confidence == .recommended)
            #expect(vcrun.matchedIndicators == ["msvcp140.dll"])
            #expect(!vcrun.alreadyInstalled)

            let d3dx = try #require(report.recommendations.first { $0.verb == "d3dx9" })
            #expect(d3dx.confidence == .recommended)

            let quartz = try #require(report.recommendations.first { $0.verb == "quartz" })
            let lav = try #require(report.recommendations.first { $0.verb == "lavfilters" })
            #expect(quartz.confidence == .optional)
            #expect(lav.confidence == .optional)

            // 验证高置信度排在可选建议之前
            let firstOptionalIndex = try #require(report.recommendations.firstIndex { $0.confidence == .optional })
            let lastRecommendedIndex = try #require(
                report.recommendations.lastIndex { $0.confidence == .recommended }
            )
            #expect(lastRecommendedIndex < firstOptionalIndex)
            _ = gameDir
        }
    }

    @Test func ignoresDLLsAlreadyBundledBesideExecutable() throws {
        try withFixture { bottleURL, gameDir, executable in
            try makeMinimalX86PE(importDLLs: ["msvcp140.dll", "d3dx9_43.dll"]).write(to: executable)
            // 同目录已附带 d3dx9_43.dll 时不再将其判为缺失运行库
            try Data([0]).write(to: gameDir.appending(path: "D3DX9_43.DLL"))

            let report = WineWinetricksDetector.inspect(executable: executable, bottleURL: bottleURL)
            #expect(report.recommendations.contains { $0.verb == "vcrun2022" })
            #expect(!report.recommendations.contains { $0.verb == "d3dx9" })
        }
    }

    @Test func marksVerbsAlreadyRecordedInWinetricksLog() throws {
        try withFixture { bottleURL, _, executable in
            try makeMinimalX86PE(importDLLs: ["vcruntime140_1.dll", "d3dcompiler_47.dll"]).write(to: executable)
            try Data("vcrun2022\n".utf8).write(to: bottleURL.appending(path: "winetricks.log"))

            let report = WineWinetricksDetector.inspect(executable: executable, bottleURL: bottleURL)
            let vcrun = try #require(report.recommendations.first { $0.verb == "vcrun2022" })
            let compiler = try #require(report.recommendations.first { $0.verb == "d3dcompiler_47" })
            #expect(vcrun.alreadyInstalled)
            #expect(!compiler.alreadyInstalled)
        }
    }

    @Test func prefersDotnetDesktopWhenRuntimeConfigExists() throws {
        try withFixture { bottleURL, gameDir, executable in
            try makeMinimalX86PE(importDLLs: ["mscoree.dll"]).write(to: executable)
            try Data("{}".utf8).write(to: gameDir.appending(path: "Game.runtimeconfig.json"))

            let report = WineWinetricksDetector.inspect(executable: executable, bottleURL: bottleURL)
            #expect(report.recommendations.contains { $0.verb == "dotnetdesktop6" })
            #expect(!report.recommendations.contains { $0.verb == "dotnet48" })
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
