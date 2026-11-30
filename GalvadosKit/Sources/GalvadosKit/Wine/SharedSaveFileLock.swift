import Darwin
import Foundation

/// Cooperates across the app, bundled CLI and generated shortcuts. Use a stable file, never unlink it.
final class SharedSaveFileLock: Sendable {
    enum Mode { case shared, exclusive, serialized }

    private let handle: FileHandle

    init(at url: URL, mode: Mode) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let descriptor = open(url.path(percentEncoded: false), O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw Self.posixError() }
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            Darwin.close(descriptor)
            throw SharedSaveError.unsafeItem
        }
        handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let operation = switch mode {
        case .shared: LOCK_SH
        case .exclusive: LOCK_EX | LOCK_NB
        case .serialized: LOCK_EX
        }
        while flock(descriptor, operation) != 0 {
            if errno == EINTR { continue }
            if errno == EWOULDBLOCK { throw SharedSaveError.gamesRunning }
            throw Self.posixError()
        }
    }

    func makeShared() throws {
        while flock(handle.fileDescriptor, LOCK_SH) != 0 {
            if errno != EINTR { throw Self.posixError() }
        }
    }

    func close() { try? handle.close() }

    private static func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
}
