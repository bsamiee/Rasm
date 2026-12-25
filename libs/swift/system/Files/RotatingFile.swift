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
        public var refresh: Duration = .seconds(5)
    }

    private struct Writer: ~Copyable {
        let file: OwnedFileDescriptor
        var size: UInt = 0
        var born = Duration.zero
        var checked: Duration?
    }

    private static let reopenings = 8

    public let url: URL
    public let policy: Policy
    private let writer = Mutex<Writer?>(nil)
    private let lastFailure = Mutex<FileError?>(nil)

    public init(_ url: URL, policy: Policy = Policy()) { (self.url, self.policy) = (url, policy) }

    public var urls: [URL] { stride(from: policy.backups, through: 0, by: -1).map(file) }

    public var failure: FileError? { lastFailure.withLock { failure in failure } }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    // --- [WRITING]

    public func append(_ data: Data, at now: Date = .now) throws(FileError) {
        do throws(FileError) {
            try writer.withLock { held throws(FileError) in held = try written(data, to: held.take(), at: .seconds(now.timeIntervalSince1970)) }
            lastFailure.withLock { failure in failure = nil }
        } catch {
            lastFailure.withLock { failure in failure = error }
            throw error
        }
    }

    private func written(_ data: Data, to held: consuming Writer?, at now: Duration) throws(FileError) -> Writer {
        let count = UInt(data.count)
        var writer = try current(held, taking: count, at: now, reopenings: Self.reopenings)
        _ = try FileError.catching(at: url.filePath) { try writer.file.descriptor.writeAll(data) }
        writer.size += count
        return writer
    }

    private func current(_ held: consuming Writer?, taking count: UInt, at now: Duration, reopenings: Int) throws(FileError) -> Writer {
        var writer =
            switch consume held {
            case let writer?: writer
            case nil: try open()
            }
        let refresh = policy.backups == 0 ? .zero : policy.refresh
        let isKnown = writer.checked.map { checked in now >= checked && now - checked < refresh } == true && !isFull(writer.size, born: writer.born, taking: count, at: now)
        switch isKnown ? true : try refreshed(&writer, taking: count, at: now) {
        case false where reopenings > 0: return try current(nil, taking: count, at: now, reopenings: reopenings - 1)
        case true, false: return writer
        }
    }

    private func refreshed(_ writer: inout Writer, taking count: UInt, at now: Duration) throws(FileError) -> Bool {
        let (descriptor, isFresh) = (writer.file.descriptor, writer.checked == nil)
        let known = try FileError.catching(at: url.filePath) { () -> (size: UInt, born: Duration)?? in
            switch try descriptor.tryLock(.exclusive) {
            case false: return .some(nil)
            case true:
                defer { _ = Result { () throws(Errno) in try descriptor.unlock() } }
                let (opened, named) = (try descriptor.stat(), try url.status())
                switch named {
                case let named? where named.identity == opened.identity && isFull(UInt(clamping: named.size), born: Duration(named.st_birthtim), taking: count, at: now):
                    try rotate()
                    return nil
                case let named? where named.identity == opened.identity:
                    try removeExpired(isFresh ? urls.dropLast() : [], at: now)
                    return (UInt(clamping: named.size), Duration(named.st_birthtim))
                case .some, nil: return nil
                }
            }
        }
        switch known {
        case (let size, let born)??: (writer.size, writer.born, writer.checked) = (size, born, now)
        case .some(nil), nil: ()
        }
        return known != nil
    }

    private func open() throws(FileError) -> Writer {
        let path = try url.localPath
        try url.deletingLastPathComponent().createDirectory(permissions: .ownerReadWriteExecute)
        return try FileError.catching(at: path) {
            let file = OwnedFileDescriptor(try FileDescriptor.open(path, .writeOnly, options: [.append, .create, .closeOnExec, .nonBlocking], permissions: .ownerReadWrite))
            switch try file.descriptor.stat().type {
            case .regular: return Writer(file: file)
            default: throw Errno.invalidArgument
            }
        }
    }

    // --- [ROTATION]

    private func isFull(_ size: UInt, born: Duration, taking count: UInt, at now: Duration) -> Bool { size > 0 && (size + count > policy.size || born <= now - policy.age) }

    private func rotate() throws(FileError) {
        try file(policy.backups).remove()
        _ = try zip(urls, urls.dropFirst()).map { older, newer throws(FileError) in try FileError.ifPresent(newer) { try newer.filePath.rename(to: older.filePath) } }
    }

    private func removeExpired(_ files: ArraySlice<URL>, at now: Duration) throws(FileError) {
        let expired = try files.filter { file throws(FileError) in try file.status().map { status in Duration(status.st_mtim) <= now - policy.age } == true }
        _ = try expired.map { file throws(FileError) in try file.remove() }
    }
}
