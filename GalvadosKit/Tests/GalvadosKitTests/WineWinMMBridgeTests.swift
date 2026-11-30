import Foundation
import Testing
@testable import GalvadosKit

struct WineWinMMBridgeTests {
    @Test func deploysBothArchitecturesWithoutChangingSourceFiles() throws {
        try withFixture { fixture in
            try WineWinMMBridge.ensureBridgeDeployed(inBottle: fixture.bottle, libraryFolder: fixture.library)
            for (arch, system) in [("i386", "syswow64"), ("x86_64", "system32")] {
                let source = try Data(contentsOf: fixture.source(arch))
                let winmm = fixture.system(system).appending(path: "winmm.dll")
                let winmb = fixture.system(system).appending(path: "winmb.dll")
                let bridge = try Data(contentsOf: winmm)
                let backing = try Data(contentsOf: winmb)
                #expect(Wine.carriesBuiltinMarker(fixture.source(arch)))
                #expect(!Wine.carriesBuiltinMarker(winmm))
                #expect(!Wine.carriesBuiltinMarker(winmb))
                #expect(backing.count == source.count)
                #expect(backing.range(of: Data("winmb.dll\0".utf8)) != nil)
                #expect(bridge.range(of: Data("winmb.timeGetTime\0".utf8)) != nil)
                #expect(bridge.range(of: Data("winmb.#3\0".utf8)) != nil)
                #expect(bridge.range(of: Data("NotifyCallbackData\0".utf8)) != nil)
            }

            let url = fixture.system("system32").appending(path: "winmm.dll")
            let previous = try Data(contentsOf: url)
            let timestamp = Date(timeIntervalSince1970: 1_000_000)
            try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: url.path)
            try WineWinMMBridge.ensureBridgeDeployed(inBottle: fixture.bottle, libraryFolder: fixture.library)
            #expect(try Data(contentsOf: url) == previous)
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect((attributes[.modificationDate] as? Date) == timestamp)
        }
    }

    @Test func preservesUnmanagedBackingFileWithoutPartiallyDeploying() throws {
        try withFixture { fixture in
            let userDLL = fixture.system("system32").appending(path: "winmb.dll")
            let userData = Data("unmanaged file".utf8)
            try userData.write(to: userDLL)
            #expect(throws: WineWinMMBridge.BridgeError.unsafePath("winmb.dll")) {
                try WineWinMMBridge.ensureBridgeDeployed(inBottle: fixture.bottle, libraryFolder: fixture.library)
            }
            #expect(try Data(contentsOf: userDLL) == userData)
            #expect(Wine.carriesBuiltinMarker(fixture.system("syswow64").appending(path: "winmm.dll")))
            #expect(!FileManager.default.fileExists(atPath: fixture.system("syswow64").appending(path: "winmb.dll").path))
        }
    }

    @Test func preservesUserWinMMAndRejectsLinkedSystemSlot() throws {
        try withFixture { fixture in
            let winmm = fixture.system("system32").appending(path: "winmm.dll")
            var native = try Data(contentsOf: fixture.source("x86_64"))
            native.replaceSubrange(0x40..<0x50, with: Wine.strippedDosStubBytes)
            try native.write(to: winmm)
            let x86Backing = fixture.system("syswow64").appending(path: "winmb.dll")
            try FileManager.default.createSymbolicLink(at: x86Backing, withDestinationURL: winmm)
            #expect(throws: WineWinMMBridge.BridgeError.unsafePath("winmb.dll")) {
                try WineWinMMBridge.ensureBridgeDeployed(inBottle: fixture.bottle, libraryFolder: fixture.library)
            }
            #expect(try Data(contentsOf: winmm) == native)

            try FileManager.default.removeItem(at: x86Backing)
            try WineWinMMBridge.ensureBridgeDeployed(inBottle: fixture.bottle, libraryFolder: fixture.library)
            #expect(try Data(contentsOf: winmm) == native)
            #expect(!FileManager.default.fileExists(atPath: fixture.system("system32").appending(path: "winmb.dll").path))
        }
    }

    @Test func detectsOnlyNativeWinMMDLLsInTheProgramDirectory() throws {
        try withFixture { fixture in
            let application = fixture.system("system32").appending(path: "game.exe")
            let dll = application.deletingLastPathComponent().appending(path: "winmm.dll")
            #expect(!WineWinMMBridge.hasLocalWinMMProxy(for: application))
            let renamed = dll.deletingLastPathComponent().appending(path: "WINMM.DLL")
            try FileManager.default.removeItem(at: dll)
            try Data(repeating: 0, count: 128).write(to: renamed)
            #expect(!WineWinMMBridge.hasLocalWinMMProxy(for: application))
            var native = try Data(contentsOf: fixture.source("x86_64"))
            native.replaceSubrange(0x40..<0x50, with: Wine.strippedDosStubBytes)
            try native.write(to: renamed)
            #expect(WineWinMMBridge.hasLocalWinMMProxy(for: application))
        }
    }

    @Test func detectsExplicitWinMMOverrides() {
        #expect(WineWinMMBridge.overridesExplicitlyConfigureWinMM("dxgi=n,b;winmm=b"))
        #expect(WineWinMMBridge.overridesExplicitlyConfigureWinMM("winmm="))
        #expect(!WineWinMMBridge.overridesRequestNativeWinMM("dxgi=n,b;winmm=b"))
        #expect(WineWinMMBridge.overridesRequestNativeWinMM("dxgi,*WINMM.dll=n,b"))
        #expect(WineWinMMBridge.mergeDLLOverrides("dxgi=n,b;", appending: "winmm=n,b") == "dxgi=n,b;winmm=n,b")
    }

    private struct Fixture {
        let root: URL
        var library: URL { root.appending(path: "Libraries") }
        var bottle: URL { root.appending(path: "Bottle") }

        func source(_ arch: String) -> URL {
            library.appending(path: "Wine").appending(path: "lib").appending(path: "wine")
                .appending(path: "\(arch)-windows").appending(path: "winmm.dll")
        }

        func system(_ directory: String) -> URL {
            bottle.appending(path: "drive_c").appending(path: "windows").appending(path: directory)
        }
    }

    private func withFixture(_ body: (Fixture) throws -> Void) throws {
        let fm = FileManager.default
        let fixture = Fixture(root: fm.temporaryDirectory.appending(path: UUID().uuidString))
        try fm.createDirectory(at: fixture.root, withIntermediateDirectories: false)
        defer { try? fm.removeItem(at: fixture.root) }
        for (arch, dir) in [("i386", "syswow64"), ("x86_64", "system32")] {
            let source = fixture.source(arch)
            let system = fixture.system(dir)
            try fm.createDirectory(at: source.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.createDirectory(at: system, withIntermediateDirectories: true)
            let binary = sourcePE(is64Bit: arch == "x86_64")
            try binary.write(to: source)
            try binary.write(to: system.appending(path: "winmm.dll"))
        }
        try body(fixture)
    }

    // A synthetic WinMM export directory with one named export and one ordinal-only export.
    private func sourcePE(is64Bit: Bool) -> Data {
        var data = Data(repeating: 0, count: 0x400)
        func put<T: FixedWidthInteger>(_ value: T, at offset: Int) {
            withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(offset..<offset + $0.count, with: $0) }
        }
        func string(_ value: String, at offset: Int) {
            data.replaceSubrange(offset..<offset + value.utf8.count, with: value.utf8)
        }
        put(UInt16(0x5A4D), at: 0)
        put(UInt32(0x80), at: 0x3C)
        string("Wine builtin DLL", at: 0x40)
        put(UInt32(0x4550), at: 0x80)
        put(UInt16(is64Bit ? 0x8664 : 0x14C), at: 0x84)
        put(UInt16(1), at: 0x86)
        let optionalSize = is64Bit ? 240 : 224
        put(UInt16(optionalSize), at: 0x94)
        put(UInt16(0x2000), at: 0x96)
        let optional = 0x98
        put(UInt16(is64Bit ? 0x20B : 0x10B), at: optional)
        let directories = optional + (is64Bit ? 112 : 96)
        put(UInt32(16), at: directories - 4)
        put(UInt32(0x1000), at: directories)
        put(UInt32(0x70), at: directories + 4)
        let section = optional + optionalSize
        put(UInt32(0x1000), at: section + 12)
        put(UInt32(0x200), at: section + 16)
        put(UInt32(0x200), at: section + 20)
        put(UInt32(0x1050), at: 0x20C) // Module name
        put(UInt32(2), at: 0x210) // Ordinal base
        put(UInt32(2), at: 0x214) // Address table entries
        put(UInt32(1), at: 0x218) // Named entries
        put(UInt32(0x1028), at: 0x21C)
        put(UInt32(0x1030), at: 0x220)
        put(UInt32(0x1034), at: 0x224)
        put(UInt32(0x1080), at: 0x228)
        put(UInt32(0x1090), at: 0x22C)
        put(UInt32(0x1060), at: 0x230)
        string("winmm.dll", at: 0x250)
        string("timeGetTime", at: 0x260)
        return data
    }
}
