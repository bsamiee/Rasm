internal import Darwin
public import Encoding
public import Foundation
internal import Synchronization
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

public final class RotatingFile: Sendable {
    // --- [STATE]

    private enum AppendOutcome {
        case written
        case replaced
    }

    private struct State: ~Copyable {
        var writer: OwnedFileDescriptor?
        var failure: DomainError<FileReason>?
    }

    public let url: URL
    public let size: UInt
    public let age: Duration
    public let backups: UInt
    private let state = Mutex<State>(State())

    public init(_ url: URL, size: UInt = 8 << 20, age: Duration = .seconds(86_400), backups: UInt = 7) {
        self.url = url
        self.size = size
        self.age = age
        self.backups = backups
    }

    // --- [OPERATIONS]

    public var urls: [URL] { stride(from: backups, through: 0, by: -1).map(file) }

    public var failure: DomainError<FileReason>? { state.withLock { held in held.failure } }

    public func append(_ data: Data, at now: Date = .now) throws(DomainError<FileReason>) {
        let expiry = Duration.seconds(now.timeIntervalSince1970) - age
        try state.withLock { held throws(DomainError<FileReason>) in
            do {
                switch FilePath(url) {
                case let path?: held.writer = try append(data, to: held.writer.take(), path: path, before: expiry)
                case nil: throw Errno.invalidArgument
                }
                held.failure = nil
            } catch {
                let failure = DomainError<FileReason>(file: url, error)
                held.failure = failure
                throw failure
            }
        }
    }

    private func append(_ data: Data, to cached: consuming OwnedFileDescriptor?, path: FilePath, before expiry: Duration) throws -> OwnedFileDescriptor {
        let initial: FileDescriptor? =
            switch consume cached {
            case let writer?: writer.intoRaw()
            case nil: nil
            }
        let terminal = sequence(state: initial) { [self] cached in
            let previous = cached.take()
            return Result<FileDescriptor?, any Error> {
                let owner = try previous.map(OwnedFileDescriptor.init) ?? open(path)
                switch try append(data, through: owner.descriptor, path: path, opening: previous == nil, before: expiry) {
                case .written: return owner.intoRaw()
                case .replaced:
                    try owner.close()
                    return nil
                }
            }
        }.first { result in
            switch result {
            case .success(nil): false
            case .success(.some), .failure: true
            }
        }
        return switch try terminal?.get() {
        case let descriptor?: OwnedFileDescriptor(descriptor)
        case nil: throw Errno.ioError
        }
    }

    private func append(_ data: Data, through descriptor: FileDescriptor, path: FilePath, opening: Bool, before expiry: Duration) throws -> AppendOutcome {
        _ = try fileCall(retryingInterrupts: true) { flock(descriptor.rawValue, LOCK_EX) }
        return try AggregateError.withCleanup(
            {
                let opened = try descriptor.stat()
                switch try url.ifPresent({ () throws(Errno) in try path.stat() }) {
                case let current? where current.inode == opened.inode && current.deviceID == opened.deviceID:
                    switch needsRotation(current, adding: data.count, before: expiry) {
                    case let shift where shift:
                        try stride(from: backups, through: 0, by: -1).forEach { index in try ageBackup(index, shifting: true, before: expiry) }
                        return AppendOutcome.replaced
                    default:
                        let oldBackups = opening ? stride(from: backups, through: 1, by: -1) : stride(from: 0, through: 1, by: -1)
                        try oldBackups.forEach { index in try ageBackup(index, shifting: false, before: expiry) }
                        _ = try descriptor.writeAll(data)
                        return AppendOutcome.written
                    }
                default: return AppendOutcome.replaced
                }
            }, cleanup: descriptor.unlock)
    }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    private func open(_ path: FilePath) throws -> OwnedFileDescriptor {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
        let owner = OwnedFileDescriptor(try FileDescriptor.open(path, .writeOnly, options: [.append, .create, .closeOnExec, .nonBlocking], permissions: .ownerReadWrite))
        return switch try owner.descriptor.stat().type {
        case .regular: owner
        default: throw Errno.invalidArgument
        }
    }

    private func needsRotation(_ stat: Stat, adding count: Int, before expiry: Duration) -> Bool {
        let current = UInt(clamping: stat.size)
        return current > 0 && (current > size || UInt(count) > size - current || Duration(stat.st_birthtim) <= expiry)
    }

    private func ageBackup(_ index: UInt, shifting: Bool, before expiry: Duration) throws {
        let target = file(index)
        let source = target.filePath
        switch try target.ifPresent({ () throws(Errno) in try source.stat() }) {
        case nil: break
        case let current? where (shifting && index == backups) || Duration(current.st_mtim) <= expiry:
            _ = try target.ifPresent { () throws(Errno) in try fileCall { unsafe source.withPlatformString { pointer in unsafe unlink(pointer) } } }
        case .some where shifting: _ = try target.ifPresent { () throws(Errno) in try source.rename(to: file(index + 1).filePath) }
        case .some: break
        }
    }
}
