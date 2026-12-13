internal import Darwin
internal import Encoding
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
        var failure: FileError?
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

    public var failure: FileError? { state.withLock { held in held.failure } }

    public func append(_ data: Data, at now: Date = .now) throws(FileError) {
        let expiry = Duration.seconds(now.timeIntervalSince1970) - age
        try state.withLock { held throws(FileError) in
            do throws(FileError) {
                switch FilePath(url) {
                case let path?: held.writer = try append(data, to: held.writer.take(), path: path, before: expiry)
                case nil: throw FileError(.invalidPath(url))
                }
                held.failure = nil
            } catch {
                held.failure = error
                throw error
            }
        }
    }

    private func append(_ data: Data, to cached: consuming OwnedFileDescriptor?, path: FilePath, before expiry: Duration) throws(FileError) -> OwnedFileDescriptor {
        let initial: FileDescriptor? =
            switch consume cached {
            case let writer?: writer.intoRaw()
            case nil: nil
            }
        let terminal = sequence(state: initial) { [self] cached in
            let previous = cached.take()
            return Result { () throws(FileError) -> FileDescriptor? in
                let owner =
                    switch previous {
                    case let raw?: OwnedFileDescriptor(raw)
                    case nil: try open(path)
                    }
                switch try append(data, through: owner.descriptor, path: path, opening: previous == nil, before: expiry) {
                case .written: return owner.intoRaw()
                case .replaced:
                    do throws(Errno) { try owner.close() } catch { throw FileError(.system(error, at: path)) }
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
        case nil: throw FileError(.system(.ioError, at: path))
        }
    }

    private func append(_ data: Data, through descriptor: FileDescriptor, path: FilePath, opening: Bool, before expiry: Duration) throws(FileError) -> AppendOutcome {
        let located = FileError.system(path)
        _ = try FileError.catching(as: located) { () throws(Errno) in try fileCall(retryingInterrupts: true) { flock(descriptor.rawValue, LOCK_EX) } }
        return try AggregateError.withCleanup(
            { () throws(FileError) -> AppendOutcome in
                let (opened, current) = try FileError.catching(as: located) { () throws(Errno) in (try descriptor.stat(), try url.ifPresent { () throws(Errno) in try path.stat() }) }
                switch current {
                case let current? where current.inode == opened.inode && current.deviceID == opened.deviceID:
                    let outcome: AppendOutcome = needsRotation(current, adding: data.count, before: expiry) ? .replaced : .written
                    let aged: StrideThrough<UInt> =
                        switch (outcome, opening) {
                        case (.replaced, _): stride(from: backups, through: 0, by: -1)
                        case (.written, true): stride(from: backups, through: 1, by: -1)
                        case (.written, false): stride(from: 0, through: 1, by: -1)
                        }
                    _ = try aged.map { index throws(FileError) in try ageBackup(index, shifting: outcome == .replaced, before: expiry) }
                    switch outcome {
                    case .written: _ = try FileError.catching { try descriptor.writeAll(data) }
                    case .replaced: break
                    }
                    return outcome
                default: return .replaced
                }
            }, cleanup: { () throws(FileError) in try FileError.catching(as: located) { () throws(Errno) in try descriptor.unlock() } }, combine: FileError.combined)
    }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    private func open(_ path: FilePath) throws(FileError) -> OwnedFileDescriptor {
        let owner = try FileError.catching {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
            return OwnedFileDescriptor(try FileDescriptor.open(path, .writeOnly, options: [.append, .create, .closeOnExec, .nonBlocking], permissions: .ownerReadWrite))
        }
        return switch try FileError.catching(as: FileError.system(path), { () throws(Errno) in try owner.descriptor.stat().type }) {
        case .regular: owner
        default: throw FileError(.system(.invalidArgument, at: path))
        }
    }

    private func needsRotation(_ stat: Stat, adding count: Int, before expiry: Duration) -> Bool {
        let current = UInt(clamping: stat.size)
        return current > 0 && (current > size || UInt(count) > size - current || Duration(stat.st_birthtim) <= expiry)
    }

    private func ageBackup(_ index: UInt, shifting: Bool, before expiry: Duration) throws(FileError) {
        let target = file(index)
        let source = target.filePath
        try FileError.catching(as: FileError.system(source)) { () throws(Errno) in
            switch try target.ifPresent({ () throws(Errno) in try source.stat() }) {
            case nil: break
            case let current? where (shifting && index == backups) || Duration(current.st_mtim) <= expiry:
                _ = try target.ifPresent { () throws(Errno) in try fileCall { unsafe source.withPlatformString { pointer in unsafe unlink(pointer) } } }
            case .some where shifting: _ = try target.ifPresent { () throws(Errno) in try source.rename(to: file(index + 1).filePath) }
            case .some: break
            }
        }
    }
}
