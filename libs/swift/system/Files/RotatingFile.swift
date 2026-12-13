internal import Darwin
internal import Encoding
public import Foundation
internal import Synchronization
internal import System

// --- [SERVICES] ------------------------------------------------------------------------

public final class RotatingFile: Sendable {
    // --- [CONFIGURATION]

    public struct Policy: Equatable, Sendable {
        public var size: UInt
        public var age: Duration
        public var backups: UInt

        public init(size: UInt = 8 << 20, age: Duration = .seconds(86_400), backups: UInt = 7) {
            self.size = size
            self.age = age
            self.backups = backups
        }
    }

    // --- [STATE]

    private enum AppendOutcome {
        case written
        case replaced
    }

    private enum DescriptorOrigin {
        case opened
        case cached
    }

    public let url: URL
    public let policy: Policy
    public var size: UInt { policy.size }
    public var age: Duration { policy.age }
    public var backups: UInt { policy.backups }
    private let writer = Mutex<OwnedFileDescriptor?>(nil)
    private let lastFailure = Mutex<FileError?>(nil)

    public init(_ url: URL, policy: Policy) {
        self.url = url
        self.policy = policy
    }

    public convenience init(_ url: URL, size: UInt = 8 << 20, age: Duration = .seconds(86_400), backups: UInt = 7) { self.init(url, policy: Policy(size: size, age: age, backups: backups)) }

    // --- [OPERATIONS]

    public var urls: [URL] { stride(from: backups, through: 0, by: -1).map(file) }

    public var failure: FileError? { lastFailure.withLock { held in held } }

    public func append(_ data: Data, at now: Date = .now) throws(FileError) {
        let expiry = Duration.seconds(now.timeIntervalSince1970) - age
        do throws(FileError) {
            let path =
                switch FilePath(url) {
                case let path?: path
                case nil: throw FileError(.invalidPath(url))
                }
            let checkedOut = writer.withLock { held in held.take() }
            let returned = try append(data, to: checkedOut, path: path, before: expiry).intoRaw()
            let excess: OwnedFileDescriptor? = writer.withLock { held in
                switch held.take() {
                case nil:
                    held = OwnedFileDescriptor(returned)
                    return nil
                case let existing?:
                    held = consume existing
                    return OwnedFileDescriptor(returned)
                }
            }
            _ = consume excess
            lastFailure.withLock { held in held = nil }
        } catch {
            lastFailure.withLock { held in held = error }
            throw error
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
                let origin: DescriptorOrigin = previous == nil ? .opened : .cached
                let owner =
                    switch previous {
                    case let raw?: OwnedFileDescriptor(raw)
                    case nil: try open(path)
                    }
                switch try append(data, through: owner.descriptor, path: path, origin: origin, before: expiry) {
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

    private func append(_ data: Data, through descriptor: FileDescriptor, path: FilePath, origin: DescriptorOrigin, before expiry: Duration) throws(FileError) -> AppendOutcome {
        let located = FileError.system(path)
        _ = try FileError.catching(as: located) { () throws(Errno) in try fileCall(retryingInterrupts: true) { flock(descriptor.rawValue, LOCK_EX) } }
        return try AggregateError.withCleanup(
            { () throws(FileError) -> AppendOutcome in
                let (opened, current) = try FileError.catching(as: located) { () throws(Errno) in (try descriptor.stat(), try url.ifPresent { () throws(Errno) in try path.stat() }) }
                switch current {
                case let current? where current.inode == opened.inode && current.deviceID == opened.deviceID:
                    let outcome: AppendOutcome = needsRotation(current, adding: data.count, before: expiry) ? .replaced : .written
                    let aged: StrideThrough<UInt> =
                        switch (outcome, origin) {
                        case (.replaced, _): stride(from: backups, through: 0, by: -1)
                        case (.written, .opened): stride(from: backups, through: 1, by: -1)
                        case (.written, .cached): stride(from: 0, through: 1, by: -1)
                        }
                    try aged.reduce(Result<Void, FileError>.success(())) { result, index in
                        result.flatMap { Result { () throws(FileError) in try ageBackup(index, shifting: outcome == .replaced, before: expiry) } }
                    }.get()
                    return switch outcome {
                    case .written: try writeChunk(data, to: descriptor)
                    case .replaced: .replaced
                    }
                default: return .replaced
                }
            }, cleanup: { () throws(FileError) in try FileError.catching(as: located) { () throws(Errno) in try descriptor.unlock() } }, combine: FileError.combined)
    }

    private func writeChunk(_ data: Data, to descriptor: FileDescriptor) throws(FileError) -> AppendOutcome {
        _ = try FileError.catching { try descriptor.writeAll(data) }
        return .written
    }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    private func open(_ path: FilePath) throws(FileError) -> OwnedFileDescriptor {
        let owner = try FileError.catching {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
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
            case let current? where (shifting && index == backups) || Duration(current.st_mtim) <= expiry:
                _ = try target.ifPresent { () throws(Errno) in try fileCall { unsafe source.withPlatformString { pointer in unsafe unlink(pointer) } } }
            case .some where shifting: _ = try target.ifPresent { () throws(Errno) in try source.rename(to: file(index + 1).filePath) }
            case .some, nil: ()
            }
        }
    }
}
