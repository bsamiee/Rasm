internal import Darwin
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
            case .ordered: .barrier
            case .persisted, .persistedWithDirectory: .full
            }
        }
    }

    public var filePath: FilePath { FilePath(self) ?? FilePath(path(percentEncoded: false)) }

    public func ifPresent<Value, Failure: Error>(_ read: () throws(Failure) -> Value) throws(Failure) -> Value? {
        do { return try read() } catch {
            return switch error as any Error {
            case CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile, .noSuchFileOrDirectory as Errno: nil
            default: throw error
            }
        }
    }

    public func canonical() throws(Errno) -> URL {
        switch unsafe filePath.withPlatformString({ path in unsafe realpath(path, nil) }) {
        case nil: throw Errno(rawValue: errno)
        case let resolved?:
            defer { unsafe free(resolved) }
            return unsafe URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: hasDirectoryPath, relativeTo: nil)
        }
    }

    // --- [REPLACEMENT]

    public func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite, durability: Durability = .ordered) throws(FileError) {
        let target =
            switch FilePath(self) {
            case let path? where path.lastComponent?.kind == .regular: path
            default: throw FileError.invalidPath(self)
            }
        let folder = target.removingLastComponent()
        let staged = folder.appending(".\(UUID().uuidString).tmp")
        try FileError.catching(at: target) {
            try FileManager.default.createDirectory(at: deletingLastPathComponent(), withIntermediateDirectories: true)
            let file = OwnedFileDescriptor(try FileDescriptor.open(staged, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: .ownerReadWrite))
            do {
                try file.descriptor.writeAll(data)
                _ = try fileCall { fchmod(file.descriptor.rawValue, permissions.rawValue) }
                switch durability.flush {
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
        do throws(Errno) {
            switch durability {
            case .atomic, .ordered, .persisted: ()
            case .persistedWithDirectory:
                let directory = OwnedFileDescriptor(try FileDescriptor.open(folder, relativeTo: .workingDirectory, .readOnly, options: [.directory, .closeOnExec]))
                try FileDescriptor.synchronize([directory.descriptor], .full)
            }
        } catch { throw FileError.replacementCommitted(target, error) }
    }

    // --- [DIRECTORIES]

    public func withTemporaryDirectory<Value, Failure: Error>(
        prefix: String? = nil, _ body: (URL) async throws(Failure) -> Value
    ) async throws(FileError) -> (outcome: Result<Value, Failure>, removed: FileError?) {
        let directory = appending(component: [prefix, UUID().uuidString].compactMap(\.self).joined(separator: "-"), directoryHint: .isDirectory)
        try FileError.catching(at: directory.filePath) {
            try FileManager.default.createDirectory(at: self, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
        }
        let outcome = await Result { () async throws(Failure) in try await body(directory) }
        do throws(FileError) {
            _ = try FileError.ifPresent(directory) { try FileManager.default.removeItem(at: directory) }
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
