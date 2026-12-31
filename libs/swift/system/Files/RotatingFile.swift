internal import Algorithms
internal import Encoding
public import Foundation
internal import MemberwiseInit
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public final class RotatingFile: Sendable {
    @MemberwiseInit(.public) public struct Policy: Equatable, Sendable {
        public var size: UInt = 8 << 20
        public var age: Duration = .seconds(86_400)
        public var backups: UInt16 = 7
        public var refresh: Duration = .seconds(5)
        public var reopenings: UInt = 8
    }

    private struct Writer: ~Copyable {
        let file: OwnedFileDescriptor
        var size: UInt = 0
        var born: Duration
        var checked: Duration?
    }

    public let url: URL
    public let policy: Policy
    private let writer = Mutex<Writer?>(nil)
    private let lastFailure = Mutex<FileError?>(nil)

    public init(_ url: URL, policy: Policy = Policy()) { (self.url, self.policy) = (url, policy) }

    public var urls: [URL] { (0...policy.backups).reversed().map { index in index == 0 ? url : url.appendingPathExtension(String(index)) } }
    public var failure: FileError? { lastFailure.withLock(\.self) }

    // --- [WRITING]

    public func append(_ data: Data, at now: Date = .now) throws(FileError) {
        try writer.withLock { held throws(FileError) in
            let failure = FileError.failure { () throws(FileError) in
                let path = try url.localPath
                try FileError.catching(at: path) {
                    let instant = try now.unixDuration
                    let appended = try (0...policy.reopenings).contains { _ in
                        held = try appendIfCurrent(data, to: held.take(), at: instant, path: path)
                        return held != nil
                    }
                    try FileError.require(appended, .system(.resourceBusy, at: path))
                }
            }
            lastFailure.withLock { $0 = failure }
            try failure?.raise()
        }
    }

    private func appendIfCurrent(_ data: Data, to held: consuming Writer?, at now: Duration, path: FilePath) throws(FileError) -> Writer? {
        let count = UInt(data.count)
        var writer =
            switch consume held {
            case let writer?: writer
            case nil: try open(path)
            }
        let isKnown =
            policy.backups > 0 && writer.checked.map { checked in now >= checked && now - checked < policy.refresh } == true && !isFull(writer.size, born: writer.born, taking: count, at: now)
        let descriptor = writer.file.descriptor
        let locked = try FileError.catching(at: path) { try !isKnown && descriptor.tryLock(.exclusive) ? descriptor : nil }
        let appended = try FileError.withCleanup { () throws(FileError) in
            try FileError.catching(at: path) {
                let opened = try descriptor.stat()
                try Errno.require(opened.size >= 0, .ioError)
                switch opened.linkCount {
                case 0: return false
                case _ where isKnown: break
                case _ where try opened.identity != path.status(followingLinks: false)?.identity: return false
                case _ where locked == nil: writer.checked = nil
                case _ where isFull(UInt(opened.size), born: opened.birth ?? writer.born, taking: count, at: now):
                    try rotate()
                    return false
                default:
                    try removeExpired(writer.checked == nil ? urls.dropLast() : [], at: now)
                    (writer.born, writer.checked) = (opened.birth ?? writer.born, now)
                }
                _ = try descriptor.writeAll(data)
                let committed = try descriptor.stat()
                try Errno.require(committed.linkCount > 0, .noSuchFileOrDirectory)
                writer.size = UInt(clamping: committed.size)
                return true
            }
        } cleanup: { () throws(FileError) in
            _ = try FileError.catching(at: path) { try locked?.unlock() }
        }
        return appended ? consume writer : nil
    }

    private func open(_ path: FilePath) throws(FileError) -> Writer {
        try url.deletingLastPathComponent().createDirectory(permissions: .ownerReadWriteExecute)
        return try FileError.catching(at: path) {
            let file = OwnedFileDescriptor(try FileDescriptor.open(path, .writeOnly, options: [.append, .create, .closeOnExec, .nonBlocking, .noFollow], permissions: .ownerReadWrite))
            let opened = try file.descriptor.stat()
            try Errno.require(opened.type == .regular, .invalidArgument)
            return Writer(file: file, born: opened.birth ?? opened.modified)
        }
    }

    // --- [ROTATION]

    private func isFull(_ size: UInt, born: Duration, taking count: UInt, at now: Duration) -> Bool { size > 0 && (size > policy.size || count > policy.size - size || now - born >= policy.age) }

    private func rotate() throws(FileError) {
        let files = urls
        try files.forEach { file throws(FileError) in
            let path = try file.localPath
            try FileError.require(try file.status(followingLinks: false)?.type != .directory, .system(.isDirectory, at: path))
        }
        _ = try FileError.ifPresent(files[0]) { try files[0].localPath.unlink() }
        try files.adjacentPairs().forEach { older, newer throws(FileError) in _ = try FileError.ifPresent(newer) { try newer.localPath.rename(to: older.localPath) } }
    }

    private func removeExpired(_ files: ArraySlice<URL>, at now: Duration) throws(FileError) {
        try files.forEach { file throws(FileError) in
            let path = try file.localPath
            let status = try file.status(followingLinks: false)
            try FileError.require(status?.type != .directory, .system(.isDirectory, at: path))
            let expired = status.map { status in now - status.modified >= policy.age } == true
            _ = try expired ? FileError.ifPresent(file) { try path.unlink() } : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Stat { fileprivate var birth: Duration? { st_birthtim.tv_sec == 0 && st_birthtim.tv_nsec == 0 ? nil : Duration(st_birthtim) } }
