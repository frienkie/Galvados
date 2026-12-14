import Foundation
import os

public enum SharedSaveDirectory: String, CaseIterable, Identifiable, Codable, Sendable {
    case documents, savedGames, localLow, roaming, local, programData

    public var id: String { rawValue }

    var folderName: String {
        switch self {
        case .documents: "Documents"
        case .savedGames: "Saved Games"
        case .localLow: "LocalLow"
        case .roaming: "Roaming"
        case .local: "Local"
        case .programData: "ProgramData"
        }
    }

    var isSelective: Bool { self == .local || self == .roaming || self == .programData }

    func defaultLocation(in root: URL) -> URL {
        let parent = switch self {
        case .localLow, .roaming, .local: root.appending(path: "AppData")
        default: root
        }
        return parent.appending(path: folderName)
    }
}

public struct SharedSaveSettings: Codable, Sendable {
    public var rootOverride: URL?
    public var directoryOverrides: [SharedSaveDirectory: URL] = [:]
    public var sharesProgramData = false

    // Recorded when a setting is saved, not when an individual bottle is migrated. This also
    // lets a brand-new bottle find saves from the previous location before any old bottle runs.
    var previousLocations: [SharedSaveDirectory: [URL]] = [:]
    var mappingRevisions: [SharedSaveDirectory: UUID]? = nil

    public static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser
        .appending(path: "Library").appending(path: "Application Support")
        .appending(path: "Galvados").appending(path: "SharedSaves")
    static let stateDirectory = defaultRoot.deletingLastPathComponent().appending(path: "SharedSaveState")
    private static let settingsFile = stateDirectory.appending(path: "Settings.plist")

    public var effectiveRoot: URL { rootOverride ?? Self.defaultRoot }

    public func location(for directory: SharedSaveDirectory) -> URL {
        directoryOverrides[directory] ?? directory.defaultLocation(in: effectiveRoot)
    }

    var enabledDirectories: [SharedSaveDirectory] {
        SharedSaveDirectory.allCases.filter { $0 != .programData || sharesProgramData }
    }

    public static func load() -> Self {
        do {
            return try read()
        } catch {
            Logger.wineKit.error("Could not read shared save settings: \(error.localizedDescription, privacy: .private)")
            return Self()
        }
    }

    static func read() throws -> Self {
        do {
            return try PropertyListDecoder().decode(Self.self, from: Data(contentsOf: settingsFile))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Self()
        }
    }

    public func save() throws {
        // Refuse changes while any Galvados-managed game is using the current mapping.
        let activity = try SharedSaveFileLock(at: Self.stateDirectory.appending(path: "Activity.lock"), mode: .exclusive)
        defer { activity.close() }
        let old = try Self.read()
        var updated = self
        updated.previousLocations = old.previousLocations
        updated.mappingRevisions = old.mappingRevisions
        try updated.validate(bottle: nil)
        for directory in SharedSaveDirectory.allCases {
            let oldLocation = Self.canonical(old.location(for: directory))
            let newLocation = Self.canonical(location(for: directory))
            guard oldLocation != newLocation else { continue }
            var history = updated.previousLocations[directory, default: []]
            if !history.contains(oldLocation) { history.append(oldLocation) }
            // A move into or above an old location would allow a recursive migration.
            guard !history.contains(where: { $0 != newLocation && Self.overlap($0, newLocation) }) else {
                throw SharedSaveError.overlappingFolders
            }
            updated.previousLocations[directory] = history
            updated.mappingRevisions = updated.mappingRevisions ?? [:]
            updated.mappingRevisions?[directory] = UUID()
        }
        try updated.validate(bottle: nil)
        try PropertyListEncoder().encode(updated).write(to: Self.settingsFile, options: .atomic)
    }

    func validate(bottle: URL?) throws {
        let locations = SharedSaveDirectory.allCases.map { location(for: $0) }
        guard effectiveRoot.isFileURL, locations.allSatisfy(\.isFileURL) else { throw SharedSaveError.invalidFolder }
        let targets = locations.map(Self.canonical)
        let options = [Self.canonical(effectiveRoot)] + targets
        let home = Self.canonical(FileManager.default.homeDirectoryForCurrentUser)
        let managedAreas = ([Self.stateDirectory, BottleData.defaultBottleDir, WhiskyWineInstaller.libraryFolder,
                             BottleData.bottleEntriesDir]
            + BottleData.registeredBottlePathsForSharedSaves() + (bottle.map { [$0] } ?? []))
            .map(Self.canonical)
        for option in options {
            guard !Self.contains(home, in: option),
                  !managedAreas.contains(where: { Self.overlap(option, $0) }) else {
                throw SharedSaveError.invalidFolder
            }
        }
        for (i, candidate) in targets.enumerated() {
            guard !targets.prefix(i).contains(where: { Self.overlap(candidate, $0) }) else {
                throw SharedSaveError.overlappingFolders
            }
        }
        for (directory, history) in previousLocations {
            let target = Self.canonical(location(for: directory))
            for old in history.map(Self.canonical) where old != target {
                guard !Self.contains(home, in: old), !Self.overlap(old, target),
                      !targets.contains(where: { Self.overlap(old, $0) }),
                      !managedAreas.contains(where: { Self.overlap(old, $0) }) else {
                    throw SharedSaveError.invalidFolder
                }
            }
        }
    }

    static func canonical(_ url: URL) -> URL {
        URL(filePath: url.standardizedFileURL.resolvingSymlinksInPath().path(percentEncoded: false),
            directoryHint: .notDirectory)
    }

    static func overlap(_ a: URL, _ b: URL) -> Bool { contains(a, in: b) || contains(b, in: a) }

    static func contains(_ child: URL, in parent: URL) -> Bool {
        let components = child.pathComponents
        let parentComponents = parent.pathComponents
        return components.count >= parentComponents.count && zip(components, parentComponents).allSatisfy { pair in
            pair.0.caseInsensitiveCompare(pair.1) == .orderedSame
        }
    }
}

public enum SharedSaveError: Error {
    case invalidFolder, overlappingFolders, gamesRunning
    case unsafeItem, ambiguousNames
}
