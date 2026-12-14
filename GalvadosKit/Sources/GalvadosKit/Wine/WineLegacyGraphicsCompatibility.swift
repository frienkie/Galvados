import Foundation

/// Identifies legacy DirectDraw / Direct3D wrappers already installed beside a game's executable.
public enum WineLegacyGraphicsCompatibility {
    public enum Wrapper: Equatable, Sendable {
        case cncDDraw
        case dgVoodoo2
        case dxWrapper
    }

    /// Discovers recognized wrapper DLLs without copying, replacing, or downloading user files.
    public static func discover(for executableURL: URL) throws -> Set<Wrapper> {
        wrappers(in: fileNames(beside: executableURL))
    }

    private static func fileNames(beside executableURL: URL) -> Set<String> {
        let directory = executableURL.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return Set(entries.compactMap { entry -> String? in
            let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
                return nil
            }
            return entry.lastPathComponent.lowercased()
        })
    }

    private static func wrappers(in names: Set<String>) -> Set<Wrapper> {
        var result = Set<Wrapper>()
        if names.contains("ddraw.dll"), names.contains("ddraw.ini") {
            result.insert(.cncDDraw)
        }
        if names.contains("dgvoodoo.conf") || names.contains("dgvoodoo2.conf") {
            result.insert(.dgVoodoo2)
        }
        if !dxWrapperModules(in: names).isEmpty {
            result.insert(.dxWrapper)
        }
        return result
    }

    private static func dxWrapperModules(in names: Set<String>) -> [String] {
        guard names.contains("dxwrapper.dll"),
              names.contains("dxwrapper.ini"),
              !names.contains("dgvoodoo.conf"),
              !names.contains("dgvoodoo2.conf") else {
            return []
        }
        // 同时支持单 stub 与 d3d8 + d3d9 双 stub 的 DxWrapper 安装
        return ["d3d8", "d3d9"].filter { names.contains($0 + ".dll") }
    }

    /// Selects only the DLLs belonging to the detected wrappers and available alongside the game.
    public static func nativeDLLOverrides(for executableURL: URL) throws -> [String] {
        nativeDLLOverrides(fromRegularFileNames: fileNames(beside: executableURL))
    }

    static func nativeDLLOverrides(fromRegularFileNames names: Set<String>) -> [String] {
        let wrappers = wrappers(in: names)

        var candidates = Set<String>()
        if wrappers.contains(.cncDDraw) {
            candidates.insert("ddraw")
        }
        if wrappers.contains(.dgVoodoo2) {
            candidates.formUnion(["ddraw", "d3d8", "d3d9"])
        }
        if wrappers.contains(.dxWrapper) {
            candidates.formUnion(dxWrapperModules(in: names))
        }
        return candidates.filter { names.contains($0 + ".dll") }.sorted()
    }
}
