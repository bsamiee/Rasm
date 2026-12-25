internal import Darwin
public import Encoding
public import Foundation
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    public enum Durability: Sendable {
        case atomic
        case ordered
        case persisted
        case persistedWithDirectory

        fileprivate var flush: FileDescriptor.Flush? {
            switch self {
            case .atomic: nil
            case .ordered, .persistedWithDirectory: .barrier
            case .persisted: .full
            }
        }
    }

    public var filePath: FilePath { FilePath(self) ?? FilePath(path(percentEncoded: false)) }

    public func ifPresent<Value, Failure: Error>(_ read: () throws(Failure) -> Value) throws(Failure) -> Value? {
        do { return try read() } catch {
            switch FileError(error) {
            case .system(.noSuchFileOrDirectory, at: _), .cocoa(CocoaError.fileNoSuchFile), .cocoa(CocoaError.fileReadNoSuchFile): return nil
            default: throw error
            }
        }
    }

    public func canonical() throws(FileError) -> URL {
        let path = try localPath
        return try FileError.catching(at: path) { try path.resolved() }.url(isDirectory: hasDirectoryPath)
    }

    public func status(followingLinks: Bool = true) throws(FileError) -> Stat? {
        let path = try localPath
        return try FileError.ifPresent(self) { try path.stat(followTargetSymlink: followingLinks) }
    }

    var localPath: FilePath {
        get throws(FileError) {
            switch FilePath(self) {
            case let path?: path
            case nil: throw .invalidPath(self)
            }
        }
    }

    // --- [CONTENTS]

    public func contents() throws(FileError) -> Data? {
        _ = try localPath
        return try FileError.ifPresent(self) { try Data(contentsOf: self) }
    }

    public func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite, durability: Durability = .ordered) throws(FileError) {
        let target =
            switch FilePath(self) {
            case let path? where path.lastComponent?.kind == .regular: try FileError.catching(at: path) { try path.followingLinks() }
            default: throw FileError.invalidPath(self)
            }
        let folder = target.removingLastComponent()
        try folder.url.createDirectory()
        switch durability {
        case .atomic, .ordered, .persisted: try Self.replace(target, with: data, permissions: permissions, durability.flush)
        case .persistedWithDirectory:
            let directory = OwnedFileDescriptor(try FileError.catching(at: folder) { try FileDescriptor.open(folder, .readOnly, options: [.directory, .closeOnExec]) })
            try Self.replace(target, with: data, permissions: permissions, durability.flush)
            do throws(Errno) { try FileDescriptor.synchronize([directory.descriptor], .full) } catch { throw FileError.replacementCommitted(target, error) }
        }
    }

    private static func replace(_ target: FilePath, with data: Data, permissions: FilePermissions, _ flush: FileDescriptor.Flush?) throws(FileError) {
        let staged = target.removingLastComponent().appending(".\(UUID().uuidString).tmp")
        try FileError.catching(at: target) {
            let file = OwnedFileDescriptor(try FileDescriptor.open(staged, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: .ownerReadWrite))
            do {
                try file.descriptor.writeAll(data)
                _ = try fileCall { fchmod(file.descriptor.rawValue, permissions.rawValue) }
                switch flush {
                case let flush?: try FileDescriptor.synchronize([file.descriptor], flush)
                case nil: ()
                }
                try file.close()
                try staged.rename(to: target)
            } catch {
                _ = Result { () throws(Errno) in try staged.unlink() }
                throw error
            }
        }
    }

    @discardableResult public func remove() throws(FileError) -> Bool { try FileError.ifPresent(self) { try FileManager.default.removeItem(at: self) } != nil }

    // --- [DIRECTORIES]

    public func createDirectory(permissions: FilePermissions? = nil) throws(FileError) {
        try FileError.catching(at: filePath) {
            try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true, attributes: permissions.map { permissions in [.posixPermissions: permissions.rawValue] })
        }
    }

    public func withTemporaryDirectory<Value, Failure: AggregateError & ClassifyingError>(prefix: String? = nil, _ body: (URL) async throws(Failure) -> Value) async throws(Failure) -> Value {
        let (outcome, removed) = try await Failure.catching { try await inTemporaryDirectory(prefix: prefix, body) }
        return try outcome.joined(with: removed)
    }

    @_disfavoredOverload public func withTemporaryDirectory<Value, Failure: Error>(prefix: String? = nil, _ body: (URL) async throws(Failure) -> Value) async throws(any Error) -> Value {
        let (outcome, removed) = try await inTemporaryDirectory(prefix: prefix, body)
        return try outcome.joined(with: removed)
    }

    private func inTemporaryDirectory<Value, Failure: Error>(
        prefix: String?, _ body: (URL) async throws(Failure) -> Value
    ) async throws(FileError) -> (outcome: Result<Value, Failure>, removed: FileError?) {
        let directory = appending(component: [prefix, UUID().uuidString].compactMap(\.self).joined(separator: "-"), directoryHint: .isDirectory)
        try createDirectory()
        try FileError.catching(at: directory.filePath) {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
        }
        let outcome = await Result { () async throws(Failure) in try await body(directory) }
        do throws(FileError) {
            try directory.remove()
            return (outcome, nil)
        } catch { return (outcome, error) }
    }

    @discardableResult public func trash() throws(FileError) -> URL? {
        try FileError.catching(at: filePath) {
            var resulting: NSURL?
            try unsafe FileManager.default.trashItem(at: self, resultingItemURL: &resulting)
            return resulting as URL?
        }
    }
}

extension Sequence<URL> {
    public func withSecurityScope<Value, Failure: Error>(_ body: () throws(Failure) -> Value) throws(Failure) -> Value {
        let accessed = filter { url in url.startAccessingSecurityScopedResource() }
        defer { accessed.forEach { url in url.stopAccessingSecurityScopedResource() } }
        return try body()
    }

    public func withSecurityScope<Value, Failure: Error>(_ body: () async throws(Failure) -> Value) async throws(Failure) -> Value {
        let accessed = filter { url in url.startAccessingSecurityScopedResource() }
        defer { accessed.forEach { url in url.stopAccessingSecurityScopedResource() } }
        return try await body()
    }
}
