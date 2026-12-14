//
//  Process+Extensions.swift
//  WhiskyKit
//
//  This file is part of Whisky.
//
//  Whisky is free software: you can redistribute it and/or modify it under the terms
//  of the GNU General Public License as published by the Free Software Foundation,
//  either version 3 of the License, or (at your option) any later version.
//
//  Whisky is distributed in the hope that it will be useful, but WITHOUT ANY WARRANTY;
//  without even the implied warranty of MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.
//  See the GNU General Public License for more details.
//
//  You should have received a copy of the GNU General Public License along with Whisky.
//  If not, see https://www.gnu.org/licenses/.
//

import Darwin
import Foundation
import os

public enum ProcessOutput: Hashable, Sendable {
    case started(Process)
    case message(String)
    case error(String)
    case terminated(Process)
}

/// Accumulates raw pipe bytes and extracts complete UTF-8 lines so multi-byte
/// sequences and single lines are never split across arbitrary read chunks.
private final class PipeLineBuffer: Sendable {
    private let storage = OSAllocatedUnfairLock(initialState: Data())

    func append(_ data: Data) -> [String] {
        guard !data.isEmpty else { return [] }
        return storage.withLock { buffer in
            buffer.append(data)
            var lines: [String] = []
            var cursor = buffer.startIndex
            let newline = UInt8(ascii: "\n")
            let carriageReturn = UInt8(ascii: "\r")
            // 单游标线性切片解码，避免每行 removeSubrange 触发的 O(L×N) 内存搬移
            while let newlineIndex = buffer[cursor...].firstIndex(of: newline) {
                var lineEnd = newlineIndex
                if lineEnd > cursor && buffer[buffer.index(before: lineEnd)] == carriageReturn {
                    lineEnd = buffer.index(before: lineEnd)
                }
                lines.append(String(decoding: buffer[cursor..<lineEnd], as: UTF8.self))
                cursor = buffer.index(after: newlineIndex)
            }
            if cursor == buffer.endIndex {
                buffer.removeAll(keepingCapacity: true)
            } else if cursor > buffer.startIndex {
                buffer.removeSubrange(buffer.startIndex..<cursor)
            }
            return lines
        }
    }

    func flushRemaining() -> String? {
        storage.withLock { buffer in
            guard !buffer.isEmpty else { return nil }
            var remaining = buffer
            buffer.removeAll()
            if remaining.last == UInt8(ascii: "\r") {
                remaining.removeLast()
            }
            return remaining.isEmpty ? nil : String(decoding: remaining, as: UTF8.self)
        }
    }
}

/// Serializes concurrent stdout/stderr writes and closing on a shared log `FileHandle`.
private final class SynchronizedLogWriter: Sendable {
    private let state: OSAllocatedUnfairLock<FileHandle?>

    init(_ fileHandle: FileHandle?) {
        self.state = OSAllocatedUnfairLock(initialState: fileHandle)
    }

    func write(_ text: String) {
        state.withLock { handle in
            handle?.write(line: text)
        }
    }

    func launch(_ process: Process) throws {
        try state.withLock { handle in
            let start = ContinuousClock.now
            do {
                try process.run()
            } catch {
                handle?.write(line: "Process spawn failed: \(error.localizedDescription)\n")
                throw error
            }
            let elapsed = start.duration(to: .now).components
            let milliseconds = elapsed.seconds * 1_000 + elapsed.attoseconds / 1_000_000_000_000_000
            handle?.write(line: "Process spawned: pid=\(process.processIdentifier), spawn=\(milliseconds) ms\n")
        }
    }

    func close() throws {
        try state.withLock { handle in
            defer { handle = nil }
            try handle?.close()
        }
    }
}

public extension Process {
    internal func runStream(
        name: String, fileHandle: FileHandle?, wrapperLease: SharedSaveFileLock? = nil
    ) throws -> AsyncStream<ProcessOutput> {
        let logWriter = SynchronizedLogWriter(fileHandle)
        let stream = makeStream(name: name, logWriter: logWriter, wrapperLease: wrapperLease)
        self.logProcessInfo(name: name)
        fileHandle?.writeInfo(for: self)
        do {
            try logWriter.launch(self)
        } catch {
            terminationHandler = nil
            try? logWriter.close()
            throw error
        }
        return stream
    }

    private func makeStream(
        name: String, logWriter: SynchronizedLogWriter, wrapperLease: SharedSaveFileLock?
    ) -> AsyncStream<ProcessOutput> {
        let pipe = Pipe()
        let errorPipe = Pipe()
        standardOutput = pipe
        standardError = errorPipe

        let stdoutBuffer = PipeLineBuffer()
        let stderrBuffer = PipeLineBuffer()

        return AsyncStream<ProcessOutput> { continuation in
            continuation.onTermination = { termination in
                switch termination {
                case .finished:
                    break
                case .cancelled:
                    guard self.isRunning else { return }
                    self.terminate()
                @unknown default:
                    break
                }
            }

            continuation.yield(.started(self))

            @Sendable func emitStdoutLines(_ lines: [String]) {
                guard !lines.isEmpty else { return }
                var logBatch = String()
                for line in lines {
                    let lineWithNewline = line + "\n"
                    continuation.yield(.message(lineWithNewline))
                    logBatch += lineWithNewline
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        Logger.wineKit.info("\(trimmed, privacy: .public)")
                    }
                }
                logWriter.write(logBatch)
            }

            @Sendable func emitStderrLines(_ lines: [String]) {
                guard !lines.isEmpty else { return }
                var logBatch = String()
                for line in lines {
                    let lineWithNewline = line + "\n"
                    continuation.yield(.error(lineWithNewline))
                    logBatch += lineWithNewline
                    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else { continue }
                    if trimmed.contains(":err:") || trimmed.hasPrefix("wine: error") {
                        Logger.wineKit.notice("\(trimmed, privacy: .public)")
                    } else {
                        Logger.wineKit.info("\(trimmed, privacy: .public)")
                    }
                }
                logWriter.write(logBatch)
            }

            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                emitStdoutLines(stdoutBuffer.append(data))
            }

            errorPipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    return
                }
                emitStderrLines(stderrBuffer.append(data))
            }

            terminationHandler = { (process: Process) in
                defer {
                    withExtendedLifetime(wrapperLease) {}
                    process.terminationHandler = nil
                }
                pipe.fileHandleForReading.readabilityHandler = nil
                errorPipe.fileHandleForReading.readabilityHandler = nil

                do {
                    let remainingOut = Self.drainBufferedBytes(from: pipe.fileHandleForReading)
                    if !remainingOut.isEmpty {
                        emitStdoutLines(stdoutBuffer.append(remainingOut))
                    }
                    if let trailingOut = stdoutBuffer.flushRemaining() {
                        emitStdoutLines([trailingOut])
                    }

                    let remainingErr = Self.drainBufferedBytes(from: errorPipe.fileHandleForReading)
                    if !remainingErr.isEmpty {
                        emitStderrLines(stderrBuffer.append(remainingErr))
                    }
                    if let trailingErr = stderrBuffer.flushRemaining() {
                        emitStderrLines([trailingErr])
                    }

                    try? pipe.fileHandleForReading.close()
                    try? errorPipe.fileHandleForReading.close()
                    try logWriter.close()
                } catch {
                    Logger.wineKit.error("Error while clearing data: \(error)")
                }

                process.logTermination(name: name)
                continuation.yield(.terminated(process))
                continuation.finish()
            }
        }
    }

    /// Reads already-buffered bytes without blocking on background daemons (such as
    /// `services.exe` or `winedevice.exe`) that still hold inherited pipe write ends.
    private static func drainBufferedBytes(from handle: FileHandle) -> Data {
        let fd = handle.fileDescriptor
        let flags = Darwin.fcntl(fd, F_GETFL)
        if flags != -1, (flags & O_NONBLOCK) == 0 {
            _ = Darwin.fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        var collected = Data()
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            let bytesRead = Darwin.read(fd, &chunk, chunk.count)
            if bytesRead > 0 {
                collected.append(contentsOf: chunk.prefix(bytesRead))
            } else {
                break
            }
        }
        return collected
    }

    private func logTermination(name: String) {
        if terminationStatus == 0 {
            Logger.wineKit.info(
                "Terminated \(name) with status code '\(self.terminationStatus, privacy: .public)'"
            )
        } else {
            Logger.wineKit.notice(
                "Terminated \(name) with status code '\(self.terminationStatus, privacy: .public)'"
            )
        }
    }

    private func logProcessInfo(name: String) {
        Logger.wineKit.info("Running process \(name)")

        if let arguments = arguments {
            Logger.wineKit.info("Arguments: `\(arguments.joined(separator: " "))`")
        }
        if let executableURL = executableURL {
            Logger.wineKit.info("Executable: `\(executableURL.path(percentEncoded: false))`")
        }
        if let directory = currentDirectoryURL {
            Logger.wineKit.info("Directory: `\(directory.path(percentEncoded: false))`")
        }
        if let environment = environment {
            Logger.wineKit.info("Environment: \(environment)")
        }
    }
}
