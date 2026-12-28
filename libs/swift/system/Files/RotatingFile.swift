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
        public var reopenings: UInt = 8
    }

    private struct Writer: ~Copyable {
        let file: OwnedFileDescriptor
        var size: UInt = 0
        var born = Duration.zero
        var checked: Duration?
    }

    public let url: URL
    public let policy: Policy
    private let writer = Mutex<Writer?>(nil)
    private let lastFailure = Mutex<FileError?>(nil)

    public init(_ url: URL, policy: Policy = Policy()) { (self.url, self.policy) = (url, policy) }

    public var urls: [URL] { stride(from: policy.backups, through: 0, by: -1).map(file) }

    public var failure: FileError? { lastFailure.withLock(\.self) }

    private func file(_ index: UInt) -> URL { index == 0 ? url : url.appendingPathExtension(String(index)) }

    // --- [WRITING]

    public func append(_ data: Data, at now: Date = .now) throws(FileError) {
        try writer.withLock { held throws(FileError) in
            do throws(FileError) {
                held = try written(data, to: held.take(), at: .seconds(now.timeIntervalSince1970), reopenings: policy.reopenings)
                lastFailure.withLock { $0 = nil }
            } catch {
                lastFailure.withLock { $0 = error }
                throw error
            }
        }
    }

    private func written(_ data: Data, to held: consuming Writer?, at now: Duration, reopenings: UInt) throws(FileError) -> Writer {
        switch try appendIfCurrent(data, to: held, at: now) {
        case let writer?: writer
        case nil where reopenings > 0: try written(data, to: nil, at: now, reopenings: reopenings - 1)
        case nil: throw .system(.resourceBusy, at: url.filePath)
        }
    }

    private func appendIfCurrent(_ data: Data, to held: consuming Writer?, at now: Duration) throws(FileError) -> Writer? {
        let count = UInt(data.count)
        var writer =
            switch consume held {
            case let writer?: writer
            case nil: try open()
            }
        let isKnown =
            policy.backups > 0 && writer.checked.map { checked in now >= checked && now - checked < policy.refresh } == true && !isFull(writer.size, born: writer.born, taking: count, at: now)
        let descriptor = writer.file.descriptor
        let appended = try FileError.catching(at: url.filePath) {
            let locked = try !isKnown && descriptor.tryLock(.exclusive) ? descriptor : nil
            let opened = isKnown ? nil : try descriptor.stat()
            switch opened {
            case nil: ()
            case let opened? where try opened.identity != url.status()?.identity: return false
            case .some where locked == nil: writer.checked = nil
            case let opened? where isFull(UInt(clamping: opened.size), born: Duration(opened.st_birthtim), taking: count, at: now):
                try rotate()
                return false
            case let opened?:
                try removeExpired(writer.checked == nil ? urls.dropLast() : [], at: now)
                (writer.size, writer.born, writer.checked) = (UInt(clamping: opened.size), Duration(opened.st_birthtim), now)
            }
            _ = try descriptor.writeAll(data)
            try locked?.unlock()
            writer.size += count
            return try locked != nil || descriptor.stat().linkCount > 0
        }
        return appended ? consume writer : nil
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

    private func rotate() throws(any Error) {
        let files = urls
        try files.first?.remove()
        try zip(files, files.dropFirst()).forEach { older, newer in _ = try FileError.ifPresent(newer) { try newer.filePath.rename(to: older.filePath) } }
    }

    private func removeExpired(_ files: ArraySlice<URL>, at now: Duration) throws(any Error) {
        let expired = try files.filter { file throws(FileError) in try file.status().map { status in Duration(status.st_mtim) <= now - policy.age } == true }
        try expired.forEach { file in try file.remove() }
    }
}
