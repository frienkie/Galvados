import Darwin
import Foundation

struct SharedSaveFiles {
    enum Kind { case directory, file, link, other }
    private let fm = FileManager.default
    let recovery: URL

    static func path(_ url: URL) -> String {
        let raw = url.path(percentEncoded: false)
        return raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
    }

    static func kind(_ url: URL) throws -> Kind? {
        var metadata = stat()
        // A trailing slash would cause lstat to follow a symlink to a directory.
        let path = Self.path(url)
        let leaf = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        guard lstat(leaf, &metadata) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        switch metadata.st_mode & mode_t(S_IFMT) {
        case mode_t(S_IFDIR): return .directory
        case mode_t(S_IFREG): return .file
        case mode_t(S_IFLNK): return .link
        default: return .other
        }
    }

    func makeDirectory(_ url: URL) throws {
        switch try Self.kind(url) {
        case .directory: return
        case nil: try fm.createDirectory(at: url, withIntermediateDirectories: false)
        default: throw SharedSaveError.unsafeItem
        }
    }

    func makeHostDirectory(_ url: URL) throws {
        let parent = url.deletingLastPathComponent()
        if try Self.kind(parent) == nil { try makeHostDirectory(parent) }
        guard try Self.kind(parent) == .directory else { throw SharedSaveError.unsafeItem }
        try makeDirectory(url)
    }

    func linkTarget(_ link: URL) throws -> URL {
        let value = try fm.destinationOfSymbolicLink(atPath: Self.path(link))
        let resolved = URL(fileURLWithPath: value, relativeTo: link.deletingLastPathComponent()).standardizedFileURL
        return URL(filePath: Self.path(resolved), directoryHint: .notDirectory)
    }

    func children(_ parent: URL) throws -> [String: URL] {
        guard try Self.kind(parent) == .directory else { throw SharedSaveError.unsafeItem }
        let names = try fm.contentsOfDirectory(atPath: Self.path(parent)).sorted()
        var result: [String: URL] = [:]
        for name in names {
            let key = name.lowercased()
            guard result[key] == nil else { throw SharedSaveError.ambiguousNames }
            result[key] = parent.appending(path: name, directoryHint: .notDirectory)
        }
        return result
    }

    /// Merge only physical files/directories. Keep unrelated destination data and never traverse
    /// links to copy or overwrite their targets. Originals survive a symlink swap as local backups.
    func merge(_ source: URL, into destination: URL, include: (String) -> Bool = { _ in true }) throws {
        guard source != destination, !SharedSaveSettings.overlap(source, destination) else { return }
        try makeDirectory(destination)
        let existing = try children(destination)
        for (key, item) in try children(source).sorted(by: { $0.key < $1.key }) where include(key) {
            guard !key.hasPrefix(".galvados-save-") else { continue }
            let target = existing[key] ?? destination.appending(path: item.lastPathComponent, directoryHint: .notDirectory)
            switch (try Self.kind(item), try Self.kind(target)) {
            case (.directory, nil), (.directory, .directory):
                try merge(item, into: target, include: include)
            case (.file, nil), (.file, .file):
                try mergeFile(item, into: target)
            case (.file, _), (.directory, _):
                // A type conflict cannot be merged without discarding the existing mapping.
                throw SharedSaveError.unsafeItem
            default:
                continue
            }
        }
    }

    func mergeFile(_ source: URL, into destination: URL) throws {
        guard try Self.kind(source) == .file else { throw SharedSaveError.unsafeItem }
        switch try Self.kind(destination) {
        case nil:
            try copyFile(source, to: destination, overwrite: false)
        case .file:
            let sourceDate = try modificationDate(source)
            guard sourceDate > (try modificationDate(destination)) else { return }
            try makeHostDirectory(recovery)
            let backup = recovery.appending(path: UUID().uuidString, directoryHint: .isDirectory)
            try makeDirectory(backup)
            try fm.copyItem(at: destination, to: backup.appending(path: destination.lastPathComponent))
            try copyFile(source, to: destination, overwrite: true, olderThan: sourceDate)
        default:
            throw SharedSaveError.unsafeItem
        }
    }

    private func modificationDate(_ url: URL) throws -> Date {
        let values = try fm.attributesOfItem(atPath: Self.path(url))
        guard let date = values[.modificationDate] as? Date else { throw SharedSaveError.unsafeItem }
        return date
    }

    private func copyFile(_ source: URL, to destination: URL, overwrite: Bool, olderThan: Date? = nil) throws {
        let staged = destination.deletingLastPathComponent().appending(path: ".galvados-save-stage-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staged) }
        try fm.copyItem(at: source, to: staged)
        if overwrite, let olderThan {
            guard try Self.kind(destination) == .file, try modificationDate(destination) < olderThan else { return }
            try fm.moveIntoPlace(staged, over: destination)
        } else {
            try fm.moveItem(at: staged, to: destination)
        }
    }

    /// Preserve the displaced local item in the same directory (including an old symlink).
    /// The staging path is always new and belongs to this operation.
    func replace(_ destination: URL, make: (URL) throws -> Void) throws {
        let parent = destination.deletingLastPathComponent()
        let staged = parent.appending(path: ".galvados-save-stage-\(UUID().uuidString)", directoryHint: .notDirectory)
        var swapped = false
        defer { if !swapped { try? fm.removeItem(at: staged) } }
        try make(staged)
        guard try Self.kind(destination) != nil else {
            try fm.moveItem(at: staged, to: destination)
            return
        }
        let backup = parent.appending(path: ".galvados-save-backup-\(UUID().uuidString)", directoryHint: .notDirectory)
        if renamex_np(Self.path(staged), Self.path(destination), UInt32(RENAME_SWAP)) == 0 {
            swapped = true
            // If naming the backup fails, the old entry is still recoverable at the staging path.
            try? fm.moveItem(at: staged, to: backup)
            return
        }
        let swapError = errno
        guard swapError == ENOTSUP || swapError == EINVAL || swapError == ENOSYS else {
            throw POSIXError(POSIXErrorCode(rawValue: swapError) ?? .EIO)
        }
        // Some external volumes do not support atomic exchange. Roll back on a failed install.
        try fm.moveItem(at: destination, to: backup)
        do {
            try fm.moveItem(at: staged, to: destination)
        } catch {
            try fm.moveItem(at: backup, to: destination)
            throw error
        }
    }

    func replaceWithLink(_ destination: URL, to target: URL) throws {
        try replace(destination) { try fm.createSymbolicLink(at: $0, withDestinationURL: target) }
    }
}
