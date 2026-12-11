internal import Darwin
package import Errors
package import Foundation
internal import Synchronization
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

package final class RotatingFile: Sendable {
    // --- [STATE]

    private struct OpenWriter: ~Copyable {
        let descriptor: OwnedFileDescriptor
        let inode: Inode
    }

    private struct OpenedFile: ~Copyable {
        let writer: OpenWriter
        let stat: Stat

        consuming func intoWriter() -> OpenWriter { writer }
    }

    private struct State: ~Copyable {
        var writer: OpenWriter?
        var failure: DomainError<FileReason>?
    }

    package let url: URL
    package let size: UInt
    package let age: Duration
    package let backups: UInt
    private let path: FilePath
    private let state = Mutex<State>(State())

    package init(_ url: URL, size: UInt = 8 << 20, age: Duration = .seconds(86_400), backups: UInt = 7) {
        self.url = url
        self.size = size
        self.age = age
        self.backups = backups
        path = url.filePath
    }

    // --- [OPERATIONS]

    package var urls: [URL] { stride(from: backups, through: 0, by: -1).map(file) }

    package var failure: DomainError<FileReason>? { state.withLock { held in held.failure } }

    package func append(_ data: Data, at now: Date = .now) throws(DomainError<FileReason>) {
        let expiry: Duration = .seconds(now.timeIntervalSince1970) - age
        try state.withLock { held throws(DomainError<FileReason>) in
            do {
                let found = try url.ifPresent { () throws(Errno) in try path.stat() }
                let opened: OpenedFile =
                    switch held.writer.take() {
                        case let writer?:
                            switch found {
                                case let stat? where writer.inode == stat.inode:
                                    OpenedFile(writer: writer, stat: stat)
                                default:
                                    try closeAndRotate(writer, adding: data.count, before: expiry)
                            }
                        case nil:
                            try rotate(adding: data.count, before: expiry)
                    }
                let current: OpenWriter =
                    if needsRotation(opened.stat, adding: data.count, before: expiry) {
                        try closeAndRotate(opened.intoWriter(), adding: data.count, before: expiry).intoWriter()
                    } else {
                        opened.intoWriter()
                    }
                let descriptor = current.descriptor.descriptor
                held.writer = consume current
                try descriptor.writeAll(data)
                held.failure = nil
            } catch {
                let failure = DomainError<FileReason>(file: url, error)
                held.failure = failure
                throw failure
            }
        }
    }

    private func closeAndRotate(_ writer: consuming OpenWriter, adding count: Int, before expiry: Duration) throws -> OpenedFile {
        try writer.descriptor.close()
        return try rotate(adding: count, before: expiry)
    }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    private func open(_ options: FileDescriptor.OpenOptions = []) throws -> OpenedFile {
        try FileManager.default.createDirectory(
            atPath: path.removingLastComponent().string,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue],
        )
        let raw = try FileDescriptor.open(path, .writeOnly, options: options.union([.append, .create, .closeOnExec]), permissions: .ownerReadWrite)
        do throws(Errno) {
            let stat = try raw.stat()
            return OpenedFile(writer: OpenWriter(descriptor: OwnedFileDescriptor(raw), inode: stat.inode), stat: stat)
        } catch {
            try AggregateError.withCleanup({ () throws -> Never in throw error }, cleanup: { try raw.closeTyped() })
        }
    }

    private func needsRotation(_ stat: Stat, adding count: Int, before expiry: Duration) -> Bool {
        let current = UInt(stat.size)
        return stat.size > 0 && (current > size || UInt(count) > size - current || Duration(stat.st_birthtim) <= expiry)
    }

    private func rotate(adding count: Int, before expiry: Duration) throws -> OpenedFile {
        let locked = try open(.exclusiveLock)
        let stat = locked.stat
        try locked.writer.descriptor.closing { _ in
            let shifting = try needsRotation(stat, adding: count, before: expiry) && url.ifPresent({ () throws(Errno) in try path.stat().inode }) == stat.inode
            for index in stride(from: backups, through: shifting ? 0 : 1, by: -1) {
                try pruneOrShift(index: index, shifting: shifting, before: expiry)
            }
        }
        return try open()
    }

    private func pruneOrShift(index: UInt, shifting: Bool, before expiry: Duration) throws {
        let target = file(index)
        let source = target.filePath
        let kept = try (index < backups || !shifting) && target.ifPresent({ () throws(Errno) in try source.stat().st_mtim }).map { modified in Duration(modified) > expiry } == true
        guard shifting || !kept else { return }
        _ = try target.ifPresent { () throws(Errno) -> Void in
            if kept {
                try source.rename(to: file(index + 1).filePath)
            } else if unsafe source.withPlatformString({ pointer in unsafe unlink(pointer) }) != 0 {
                throw Errno(rawValue: errno)
            }
        }
    }
}
