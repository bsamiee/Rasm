import Darwin
import Dispatch
import Errors
package import Foundation
import Synchronization
import System

// --- [SERVICES] ------------------------------------------------------------------------

package final class RotatingFile: Sendable {
    // --- [STATE]

    private struct State {
        var writer: (descriptor: FileDescriptor, inode: Inode)?
        var failure: FileError?
    }

    package let url: URL
    package let size: UInt
    package let age: Duration
    package let backups: UInt
    private let path: FilePath
    private let queue: DispatchQueue
    private let state = Mutex<State>(State())

    package init(_ url: URL, size: UInt = 8 << 20, age: Duration = .seconds(86_400), backups: UInt = 7) {
        self.url = url
        self.size = size
        self.age = age
        self.backups = backups
        path = url.filePath
        queue = DispatchQueue(label: "\(String(reflecting: RotatingFile.self)).\(url.lastPathComponent)")
    }

    deinit {
        let descriptor = state.withLock { state in state.writer.take()?.descriptor }
        if let descriptor { _ = Darwin.close(descriptor.rawValue) }
    }

    // --- [OPERATIONS]

    package var urls: [URL] { stride(from: backups, through: 0, by: -1).map(file) }

    package var failure: FileError? { state.withLock { held in held.failure } }

    package func append(_ data: Data, at now: Date = .now) throws(FileError) {
        let expiry: Duration = .seconds(now.timeIntervalSince1970) - age
        let outcome: Result<Void, FileError> = queue.sync {
            let outcome: Result<Void, FileError> = Result { () throws in
                let found = try url.ifPresent { () throws(Errno) in try path.stat() }
                let existing = state.withLock { held in held.writer.take() }
                let opened: (descriptor: FileDescriptor, stat: Stat) =
                    switch (existing, found) {
                        case (let writer?, let stat?) where writer.inode == stat.inode:
                            (writer.descriptor, stat)
                        case (let writer?, _):
                            try closeAndRotate(writer.descriptor, adding: data.count, before: expiry)
                        case (nil, _):
                            try rotate(adding: data.count, before: expiry)
                    }
                let current: (descriptor: FileDescriptor, stat: Stat) =
                    needsRotation(opened.stat, adding: data.count, before: expiry)
                    ? try closeAndRotate(opened.descriptor, adding: data.count, before: expiry)
                    : opened
                state.withLock { held in held.writer = (current.descriptor, current.stat.inode) }
                try current.descriptor.writeAll(data)
            }
            .mapError { error in FileError(file: url, error) }
            state.withLock { held in held.failure = if case .failure(let failure) = outcome { failure } else { nil } }
            return outcome
        }
        try outcome.get()
    }

    private func closeAndRotate(_ descriptor: FileDescriptor, adding count: Int, before expiry: Duration) throws -> (descriptor: FileDescriptor, stat: Stat) {
        try descriptor.close()
        return try rotate(adding: count, before: expiry)
    }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    private func open(_ options: FileDescriptor.OpenOptions = []) throws -> (descriptor: FileDescriptor, stat: Stat) {
        try FileManager.default.createDirectory(
            atPath: path.removingLastComponent().string,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue],
        )
        let descriptor = try FileDescriptor.open(path, .writeOnly, options: options.union([.append, .create, .closeOnExec]), permissions: .ownerReadWrite)
        do throws(Errno) {
            return (descriptor, try descriptor.stat())
        } catch {
            if case .failure(let cleanup) = Result(catching: descriptor.close) {
                throw AggregateError<any Error>(first: error, remaining: [cleanup])
            }
            throw error
        }
    }

    private func needsRotation(_ stat: Stat, adding count: Int, before expiry: Duration) -> Bool {
        stat.size > 0 && (UInt(stat.size) + UInt(count) > size || Duration(stat.st_birthtim) <= expiry)
    }

    private func rotate(adding count: Int, before expiry: Duration) throws -> (descriptor: FileDescriptor, stat: Stat) {
        let locked = try open(.exclusiveLock)
        try locked.descriptor.closing {
            let shifting = try needsRotation(locked.stat, adding: count, before: expiry) && url.ifPresent({ () throws(Errno) in try path.stat().inode }) == locked.stat.inode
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
            } else if unsafe unlink(source.string) != 0 {
                throw Errno(rawValue: errno)
            }
        }
    }
}
