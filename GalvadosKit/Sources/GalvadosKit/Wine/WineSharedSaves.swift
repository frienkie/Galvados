import Foundation
import os

/// Synchronizes folder changes across managed launches without holding a Swift lock over an await.
struct WineSharedSaves {
    final class Session: Sendable {
        private let activity: SharedSaveFileLock
        private let bottleActivity: SharedSaveFileLock
        private let bottle: URL
        private let state: URL
        private let legacyRoots: [URL]
        private let settings: SharedSaveSettings

        fileprivate init(
            activity: SharedSaveFileLock, bottleActivity: SharedSaveFileLock, bottle: URL,
            state: URL, legacyRoots: [URL], settings: SharedSaveSettings
        ) {
            self.activity = activity
            self.bottleActivity = bottleActivity
            self.bottle = bottle
            self.state = state
            self.legacyRoots = legacyRoots
            self.settings = settings
        }

        func finish() {
            defer { activity.close() }
            bottleActivity.close()
            do {
                let mutation = try WineSharedSaves.mutationLock(at: state)
                defer { mutation.close() }
                // Don't replace any paths while another managed game is still using this bottle.
                let idle = try WineSharedSaves.bottleLock(bottle, mode: .exclusive)
                defer { idle.close() }
                try WineSharedSaves(bottle: bottle, settings: settings, state: state, legacyRoots: legacyRoots)
                    .reconcile(phase: .finish)
            } catch SharedSaveError.gamesRunning {
                // The last session to exit will collect new save folders.
            } catch {
                WineSharedSaves.log(error)
            }
        }
    }

    static func begin(bottle: URL) throws -> Session {
        let state = SharedSaveSettings.stateDirectory
        let activity = try SharedSaveFileLock(at: state.appending(path: "Activity.lock"), mode: .shared)
        let settings = try SharedSaveSettings.read()
        let legacy = BottleData.legacyAppDataRoots
        let mutation = try mutationLock(at: state)
        defer { mutation.close() }
        let bottle = SharedSaveSettings.canonical(bottle)
        let lease: SharedSaveFileLock
        do {
            lease = try bottleLock(bottle, mode: .exclusive)
        } catch SharedSaveError.gamesRunning {
            let existing = try bottleLock(bottle, mode: .shared)
            return Session(activity: activity, bottleActivity: existing, bottle: bottle,
                           state: state, legacyRoots: legacy, settings: settings)
        }
        do {
            try Self(bottle: bottle, settings: settings, state: state, legacyRoots: legacy).reconcile(phase: .prepare)
        } catch {
            // A bad or disconnected mount must not make the game unlaunchable. Keep its current
            // paths in place, and retry on the next managed launch.
            log(error)
        }
        try lease.makeShared()
        return Session(activity: activity, bottleActivity: lease, bottle: bottle,
                       state: state, legacyRoots: legacy, settings: settings)
    }

    private static func mutationLock(at state: URL) throws -> SharedSaveFileLock {
        try SharedSaveFileLock(at: state.appending(path: "Migration.lock"), mode: .serialized)
    }

    private static func bottleLock(_ bottle: URL, mode: SharedSaveFileLock.Mode) throws -> SharedSaveFileLock {
        // The physical bottle is the lock identity, regardless of alias spelling or launcher.
        try SharedSaveFileLock(at: bottle.appending(path: ".galvados-shared-saves.lock"), mode: mode)
    }

    private static func log(_ error: Error) {
        Logger.wineKit.error("Shared save mapping skipped: \(error.localizedDescription, privacy: .private)")
    }

    enum Phase { case prepare, finish }

    private static let excludedNames: Set<String> = [
        "microsoft", "windows", "application data", "local settings", "package cache", "packages",
        "programs", "wine", "codeweavers", "nvidia", "nvidia corporation", "amd", "intel", "d3dscache",
        "temp", "tmp", "cache", "caches", "code cache", "gpucache", "shadercache", "shader cache",
        "dawnwebgpucache", "dawngraphitecache", "grshadercache", "inetcache", "crashpad", "crashreports",
        "crash reports", "crashdumps", "crashes", "logs", "elevateddiagnostics", "connecteddevicesplatform",
        "virtualstore", "squirreltemp", "pip", "npm-cache", "installer", "downloaded installations"
    ]

    let bottle: URL
    let settings: SharedSaveSettings
    let state: URL
    let legacyRoots: [URL]

    private var files: SharedSaveFiles { SharedSaveFiles(recovery: state.appending(path: "Recovery")) }

    func reconcile(phase: Phase) throws {
        try settings.validate(bottle: bottle)
        let drive = bottle.appending(path: "drive_c", directoryHint: .notDirectory)
        guard try SharedSaveFiles.kind(drive) == .directory else { return }
        let users = drive.appending(path: "users", directoryHint: .notDirectory)
        guard try SharedSaveFiles.kind(users) == .directory else { return }
        var targets: [SharedSaveDirectory: URL] = [:]
        // 单次 reconcile 内缓存合法旧路径与已导入收据，避免多次重复解码 BottleVM.plist 与 Imports.plist
        let allowedRoots = allowedLegacyRoots
        var importsCache: [Import]?
        for directory in settings.enabledDirectories {
            let target = SharedSaveSettings.canonical(settings.location(for: directory))
            do {
                try files.makeHostDirectory(target)
                if phase == .prepare {
                    try importPreviousLocations(
                        of: directory,
                        into: target,
                        allowedRoots: allowedRoots,
                        importsCache: &importsCache
                    )
                }
                targets[directory] = target
            } catch { Self.log(error) }
        }

        for (name, profile) in try files.children(users) where !name.hasPrefix(".") && !Self.isTemplateProfile(name) {
            guard try SharedSaveFiles.kind(profile) == .directory else { continue }
            for directory in [SharedSaveDirectory.documents, .savedGames] {
                guard phase == .prepare, let target = targets[directory] else { continue }
                attempt {
                    let folder = try child(directory.folderName, in: profile)
                    try mapWhole(folder, to: target, directory: directory)
                }
            }
            attempt {
                let appData = try child("AppData", in: profile)
                if phase == .prepare { try makeLocalAppData(appData, allowedRoots: allowedRoots) }
                guard try SharedSaveFiles.kind(appData) == .directory else { return }
                for directory in [SharedSaveDirectory.localLow, .roaming, .local] {
                    guard let target = targets[directory] else { continue }
                    attempt {
                        let folder = try child(directory.folderName, in: appData)
                        if directory.isSelective {
                            try files.makeDirectory(folder)
                            var localParentMemo: [URL: Bool] = [:]
                            try mapChildren(
                                in: folder, to: target, directory: directory, relative: [], memo: &localParentMemo
                            )
                        } else if phase == .prepare {
                            try mapWhole(folder, to: target, directory: directory)
                        }
                    }
                }
            }
        }
        attempt {
            let programData = try child("ProgramData", in: drive)
            if let target = targets[.programData] {
                try files.makeDirectory(programData)
                var localParentMemo: [URL: Bool] = [:]
                try mapChildren(
                    in: programData, to: target, directory: .programData, relative: [], memo: &localParentMemo
                )
            } else if !settings.sharesProgramData, phase == .prepare, try SharedSaveFiles.kind(programData) == .directory {
                try unmapProgramData(programData, relative: [])
            }
        }
    }

    private func attempt(_ body: () throws -> Void) {
        do { try body() } catch { Self.log(error) }
    }

    private static func isTemplateProfile(_ name: String) -> Bool {
        ["public", "default", "default user", "all users"].contains(name)
    }

    private func child(_ name: String, in directory: URL) throws -> URL {
        try files.children(directory)[name.lowercased()] ?? directory.appending(path: name, directoryHint: .notDirectory)
    }

    private var allowedLegacyRoots: [URL] {
        let protected = ([bottle, state, BottleData.defaultBottleDir, WhiskyWineInstaller.libraryFolder]
            + BottleData.registeredBottlePathsForSharedSaves()).map(SharedSaveSettings.canonical)
        let home = SharedSaveSettings.canonical(FileManager.default.homeDirectoryForCurrentUser)
        return Set(legacyRoots.filter(\.isFileURL).map(SharedSaveSettings.canonical))
            .filter { candidate in
                !SharedSaveSettings.contains(home, in: candidate)
                    && !protected.contains { SharedSaveSettings.overlap(candidate, $0) }
            }
            .sorted { $0.path < $1.path }
    }

    private func makeLocalAppData(_ appData: URL, allowedRoots: [URL]) throws {
        guard try SharedSaveFiles.kind(appData) == .link else {
            try files.makeDirectory(appData)
            return
        }
        let target = SharedSaveSettings.canonical(try files.linkTarget(appData))
        guard allowedRoots.contains(target) else {
            throw SharedSaveError.unsafeItem
        }
        let kind = try SharedSaveFiles.kind(target)
        guard kind == nil || kind == .directory else { throw SharedSaveError.unsafeItem }
        try files.replace(appData) { staged in
            try files.makeDirectory(staged)
            guard kind == .directory else { return }
            // The legacy setting could point to a broad host folder such as ~/Documents.
            // Import only the three Windows AppData branches, never the rest of that folder.
            for directory in [SharedSaveDirectory.localLow, .roaming, .local] {
                let old = try child(directory.folderName, in: target)
                if try SharedSaveFiles.kind(old) == .directory {
                    try files.merge(old, into: staged.appending(path: directory.folderName))
                }
            }
        }
    }

    private func mapWhole(_ folder: URL, to target: URL, directory: SharedSaveDirectory) throws {
        switch try SharedSaveFiles.kind(folder) {
        case .directory: try files.merge(folder, into: target)
        case .link:
            let linked = try files.linkTarget(folder)
            if linked.path(percentEncoded: false) == target.path(percentEncoded: false),
               try SharedSaveFiles.kind(linked) == .directory { return }
            if let old = knownTarget(linked, directory: directory, relative: []) {
                try files.merge(old, into: target)
            } else if directory == .documents && isHostDocuments(linked) {
                // Wine's default link exposes all macOS Documents. Do not import unrelated files.
                // Leave that directory untouched and retain the old link in the local backup.
            } else {
                throw SharedSaveError.unsafeItem
            }
        case nil: break
        default: throw SharedSaveError.unsafeItem
        }
        try files.replaceWithLink(folder, to: target)
    }

    private func isHostDocuments(_ linked: URL) -> Bool {
        let documents = FileManager.default.homeDirectoryForCurrentUser.appending(path: "Documents")
        return SharedSaveSettings.canonical(linked) == SharedSaveSettings.canonical(documents)
    }

    /// Walk down only when a directory mixes eligible files with excluded children. Otherwise
    /// link the complete save subtree so new saves go straight to the shared location.
    private func mapChildren(
        in local: URL,
        to shared: URL,
        directory: SharedSaveDirectory,
        relative: [String],
        memo: inout [URL: Bool]
    ) throws {
        let localEntries = try files.children(local)
        let sharedEntries = try files.children(shared)
        for key in Set(localEntries.keys).union(sharedEntries.keys).sorted() where Self.isEligible(key) {
            attempt {
                guard let entry = localEntries[key] ?? sharedEntries[key] else { return }
                let name = entry.lastPathComponent
                let source = localEntries[key] ?? local.appending(path: name, directoryHint: .notDirectory)
                let target = sharedEntries[key] ?? shared.appending(path: name, directoryHint: .notDirectory)
                let parts = relative + [name]
                switch (try SharedSaveFiles.kind(source), try SharedSaveFiles.kind(target)) {
                case (.directory, nil), (.directory, .directory):
                    try files.makeDirectory(target)
                    if try needsLocalParent(source, memo: &memo) || needsLocalParent(target, memo: &memo) {
                        try mapChildren(in: source, to: target, directory: directory, relative: parts, memo: &memo)
                    } else {
                        try files.merge(source, into: target, include: Self.isEligible)
                        try files.replaceWithLink(source, to: target)
                        memo.removeValue(forKey: source)
                        memo.removeValue(forKey: target)
                    }
                case (nil, .directory):
                    if try needsLocalParent(target, memo: &memo) {
                        try files.makeDirectory(source)
                        memo.removeValue(forKey: source)
                        try mapChildren(in: source, to: target, directory: directory, relative: parts, memo: &memo)
                    } else {
                        try files.replaceWithLink(source, to: target)
                        memo.removeValue(forKey: source)
                    }
                case (.link, let kind):
                    let linked = try files.linkTarget(source)
                    if kind == nil || kind == .directory,
                       let old = knownTarget(linked, directory: directory, relative: parts) {
                        if try needsLocalParent(old, memo: &memo) {
                            // A game may create a cache after a clean subtree was linked. Stop
                            // sharing that parent, but keep its current contents for recovery.
                            try files.replace(source) { try files.merge(old, into: $0) }
                            try files.makeDirectory(target)
                            memo.removeValue(forKey: source)
                            memo.removeValue(forKey: target)
                            try mapChildren(in: source, to: target, directory: directory, relative: parts, memo: &memo)
                        } else if SharedSaveFiles.path(old) != SharedSaveFiles.path(target) {
                            try files.merge(old, into: target, include: Self.isEligible)
                            try files.replaceWithLink(source, to: target)
                            memo.removeValue(forKey: source)
                            memo.removeValue(forKey: target)
                        }
                    } else if !relative.isEmpty, kind == nil || kind == .file,
                              SharedSaveFiles.path(linked) != SharedSaveFiles.path(target),
                              let old = knownTarget(linked, directory: directory, relative: parts, kind: .file) {
                        try files.mergeFile(old, into: target)
                        try files.replaceWithLink(source, to: target)
                    }
                case (.file, nil), (.file, .file):
                    guard !relative.isEmpty else { return }
                    try files.mergeFile(source, into: target)
                    try files.replaceWithLink(source, to: target)
                case (nil, .file) where !relative.isEmpty:
                    try files.replaceWithLink(source, to: target)
                default: break // Direct files at the root and unknown links stay local.
                }
            }
        }
    }

    private static func isEligible(_ name: String) -> Bool {
        !name.hasPrefix(".") && !excludedNames.contains(name)
    }

    private func needsLocalParent(_ directory: URL, memo: inout [URL: Bool]) throws -> Bool {
        if let cached = memo[directory] {
            return cached
        }
        let needsLocal = try files.children(directory).contains { key, url in
            let kind = try SharedSaveFiles.kind(url)
            if !Self.isEligible(key) || kind == .link || kind == .other { return true }
            if kind == .directory { return try needsLocalParent(url, memo: &memo) }
            return false
        }
        memo[directory] = needsLocal
        return needsLocal
    }

    private func unmapProgramData(_ folder: URL, relative: [String]) throws {
        for (key, child) in try files.children(folder) where Self.isEligible(key) {
            let parts = relative + [child.lastPathComponent]
            switch try SharedSaveFiles.kind(child) {
            case .link:
                let linked = try files.linkTarget(child)
                if let old = knownTarget(linked, directory: .programData, relative: parts) {
                    try files.replace(child) { try files.merge(old, into: $0) }
                } else if let old = knownTarget(linked, directory: .programData, relative: parts, kind: .file) {
                    try files.replace(child) { try files.mergeFile(old, into: $0) }
                }
            case .directory: try unmapProgramData(child, relative: parts)
            default: break
            }
        }
    }

    private func knownTarget(
        _ linked: URL, directory: SharedSaveDirectory, relative: [String], kind: SharedSaveFiles.Kind = .directory
    ) -> URL? {
        let roots = [settings.location(for: directory)] + settings.previousLocations[directory, default: []]
        for root in roots.map(SharedSaveSettings.canonical) {
            var expected = root
            var valid = true
            for (index, component) in relative.enumerated() {
                let expectedKind: SharedSaveFiles.Kind = index == relative.count - 1 ? kind : .directory
                guard let next = try? child(component, in: expected), (try? SharedSaveFiles.kind(next)) == expectedKind else {
                    valid = false
                    break
                }
                expected = next
            }
            if valid, linked.path(percentEncoded: false) == expected.path(percentEncoded: false),
               (try? SharedSaveFiles.kind(expected)) == kind { return expected }
        }
        return nil
    }

    private struct Import: Codable, Equatable {
        let directory: SharedSaveDirectory
        let source: URL
        let destination: URL
        let revision: UUID?
    }

    private func importPreviousLocations(
        of directory: SharedSaveDirectory,
        into target: URL,
        allowedRoots: [URL],
        importsCache: inout [Import]?
    ) throws {
        let receipt = state.appending(path: "Imports.plist")
        var imports: [Import]
        if let existing = importsCache {
            imports = existing
        } else {
            try files.makeHostDirectory(state)
            let kind = try SharedSaveFiles.kind(receipt)
            guard kind == nil || kind == .file else { throw SharedSaveError.unsafeItem }
            imports = kind == .file ? try PropertyListDecoder().decode([Import].self, from: Data(contentsOf: receipt)) : []
            importsCache = imports
        }
        let legacy: [URL]
        if [.localLow, .roaming, .local].contains(directory) {
            legacy = try allowedRoots.compactMap { root in
                guard try SharedSaveFiles.kind(root) == .directory else { return nil }
                return try child(directory.folderName, in: root)
            }
        } else {
            legacy = []
        }
        let history = settings.previousLocations[directory, default: []]
        let importsToCheck = legacy.map { ($0, nil as UUID?) }
            + history.map { ($0, settings.mappingRevisions?[directory]) }
        for (old, revision) in importsToCheck {
            let source = SharedSaveSettings.canonical(old)
            guard !SharedSaveSettings.overlap(source, target), try SharedSaveFiles.kind(old) == .directory else { continue }
            let entry = Import(directory: directory, source: source, destination: target, revision: revision)
            guard !imports.contains(entry) else { continue }
            if directory.isSelective {
                for (key, folder) in try files.children(source) where Self.isEligible(key) {
                    guard try SharedSaveFiles.kind(folder) == .directory else { continue }
                    let destination = try child(folder.lastPathComponent, in: target)
                    try files.merge(folder, into: destination, include: Self.isEligible)
                }
            } else {
                try files.merge(source, into: target)
            }
            imports.append(entry)
            importsCache = imports
            try PropertyListEncoder().encode(imports).write(to: receipt, options: .atomic)
        }
    }
}
