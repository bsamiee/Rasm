internal import Darwin
public import Foundation
internal import MemberwiseInit
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public final class RotatingFile: Sendable {
    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public var size: UInt = 8 << 20
        public var age: Duration = .seconds(86_400)
        public var backups: UInt = 7
    }

    private struct State: ~Copyable {
        var writer: OwnedFileDescriptor?
        var failure: FileError?
    }

    public let url: URL
    public let policy: Policy
    private let state = Mutex(State())

    public init(_ url: URL, policy: Policy = Policy()) { (self.url, self.policy) = (url, policy) }

    public var urls: [URL] { stride(from: policy.backups, through: 0, by: -1).map(file) }

    public var failure: FileError? { state.withLock { held in held.failure } }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    // --- [WRITING]

    public func append(_ data: Data, at now: Date = .now) throws(FileError) {
        let expiry = Duration.seconds(now.timeIntervalSince1970) - policy.age
        try state.withLock { held throws(FileError) in
            do throws(FileError) {
                held.writer = try append(data, through: held.writer.take(), before: expiry)
                held.failure = nil
            } catch {
                held.failure = error
                throw error
            }
        }
    }

    private func append(_ data: Data, through cached: consuming OwnedFileDescriptor?, before expiry: Duration) throws(FileError) -> OwnedFileDescriptor {
        let writer =
            switch consume cached {
            case let writer?: writer
            case nil: try open(expiring: expiry)
            }
        let isWritten = try FileError.catching(at: url.filePath) {
            let descriptor = writer.descriptor
            _ = try fileCall(retryingInterrupts: true) { flock(descriptor.rawValue, LOCK_EX) }
            defer { _ = flock(descriptor.rawValue, LOCK_UN) }
            let opened = try descriptor.stat()
            switch try url.ifPresent({ try url.filePath.stat() }) {
            case let current? where current.identity == opened.identity && isFull(current, adding: data.count, before: expiry):
                try rotate()
                return false
            case let current? where current.identity == opened.identity:
                try descriptor.writeAll(data)
                return true
            case .some, nil: return false
            }
        }
        return isWritten ? writer : try append(data, through: nil, before: expiry)
    }

    private func open(expiring expiry: Duration) throws(FileError) -> OwnedFileDescriptor {
        try FileError.catching(at: url.filePath) {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
            let owner = OwnedFileDescriptor(try FileDescriptor.open(url.filePath, .writeOnly, options: [.append, .create, .closeOnExec, .nonBlocking], permissions: .ownerReadWrite))
            switch try owner.descriptor.stat().type {
            case .regular: try removeExpired(urls.dropLast(), before: expiry)
            default: throw Errno.invalidArgument
            }
            return owner
        }
    }

    // --- [ROTATION]

    private func isFull(_ current: Stat, adding count: Int, before expiry: Duration) -> Bool {
        current.size > 0 && (UInt(clamping: current.size) + UInt(count) > policy.size || Duration(current.st_birthtim) <= expiry)
    }

    private func rotate() throws {
        try stride(from: policy.backups, to: 0, by: -1).forEach { index in
            let source = file(index - 1)
            _ = try source.ifPresent { try source.filePath.rename(to: file(index).filePath) }
        }
        _ = try url.ifPresent { try url.filePath.unlink() }
    }

    private func removeExpired(_ files: ArraySlice<URL>, before expiry: Duration) throws {
        try files.filter { file in try file.ifPresent { try Duration(file.filePath.stat().st_mtim) <= expiry } == true }.forEach { file in _ = try file.ifPresent { try file.filePath.unlink() } }
    }
}
