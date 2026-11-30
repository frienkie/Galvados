import Foundation

/// Identifies legacy DirectDraw / Direct3D wrappers already installed beside a game's executable.
public enum WineLegacyGraphicsCompatibility {
    public enum Wrapper: Equatable, Sendable {
        case cncDDraw
        case dgVoodoo2
    }

    /// Discovers recognized wrapper DLLs without copying, replacing, or downloading user files.
    public static func discover(for executableURL: URL) throws -> Set<Wrapper> {
        let directory = executableURL.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let names = Set(entries.compactMap { entry -> String? in
            let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true else {
                return nil
            }
            return entry.lastPathComponent.lowercased()
        })

        var result = Set<Wrapper>()
        if names.contains("ddraw.dll"), names.contains("ddraw.ini") {
            result.insert(.cncDDraw)
        }
        if names.contains("dgvoodoo.conf") || names.contains("dgvoodoo2.conf") {
            result.insert(.dgVoodoo2)
        }
        return result
    }

    /// Selects only the DLLs belonging to the detected wrappers and available alongside the game.
    public static func nativeDLLOverrides(for executableURL: URL) throws -> [String] {
        let wrappers = try discover(for: executableURL)
        guard !wrappers.isEmpty else { return [] }

        let directory = executableURL.deletingLastPathComponent()
        let entries = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        let available = Set(entries.compactMap { entry -> String? in
            let values = try? entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values?.isRegularFile == true, values?.isSymbolicLink != true,
                  entry.pathExtension.lowercased() == "dll" else { return nil }
            return entry.deletingPathExtension().lastPathComponent.lowercased()
        })

        var candidates = Set<String>()
        if wrappers.contains(.cncDDraw) {
            candidates.insert("ddraw")
        }
        if wrappers.contains(.dgVoodoo2) {
            candidates.formUnion(["ddraw", "d3d8", "d3d9"])
        }
        return candidates.intersection(available).sorted()
    }
}
