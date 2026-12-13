internal import Darwin
internal import Encoding
public import Foundation
public import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    public enum ReplacementDurability: Sendable {
        case atomic
        case content
        case contentAndDirectory
    }

    package var filePath: FilePath { FilePath(self) ?? FilePath(path(percentEncoded: false)) }

    public func ifPresent<Value, Failure: Error>(_ read: () throws(Failure) -> Value) throws(Failure) -> Value? {
        do { return try read() } catch {
            return switch error as any Error {
            case CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile, .noSuchFileOrDirectory as Errno: nil
            default: throw error
            }
        }
    }

    public func canonical() throws(Errno) -> URL {
        switch FilePath(self) {
        case nil: throw .invalidArgument
        case let file?:
            switch unsafe file.withPlatformString({ path in unsafe realpath(path, nil) }) {
            case nil: throw Errno(rawValue: errno)
            case let resolved?:
                defer { unsafe free(resolved) }
                return unsafe URL(fileURLWithFileSystemRepresentation: resolved, isDirectory: hasDirectoryPath, relativeTo: nil)
            }
        }
    }

    public func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite, durability: ReplacementDurability = .content) throws(FileError) {
        let path = FilePath(self)
        switch (path, path?.lastComponent) {
        case let (target?, name?) where name.kind == .regular:
            let parent = deletingLastPathComponent()
            let directory = try FileError.catching {
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                return OwnedFileDescriptor(try FileDescriptor.open(target.removingLastComponent(), .readOnly, options: [.directory, .closeOnExec]))
            }
            try directory.closing(parent) { directory throws(FileError) in
                let staging = FilePath(".\(UUID().uuidString).tmp")
                let staged = target.removingLastComponent().appending(staging.components)
                let file = try FileError.catching(as: FileError.system(staged)) { () throws(Errno) in
                    OwnedFileDescriptor(try FileDescriptor.open(staging, relativeTo: directory, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: .ownerReadWrite))
                }
                try file.closing(self) { file throws(FileError) in
                    do throws(FileError) {
                        _ = try FileError.catching { try file.writeAll(data) }
                        try FileError.catching(as: FileError.system(staged)) { () throws(Errno) in
                            _ = try fileCall { fchmod(file.rawValue, permissions.rawValue) }
                            switch durability {
                            case .atomic: break
                            case .content: try file.flushContent()
                            case .contentAndDirectory: _ = try fileCall(retryingInterrupts: true) { fsync(file.rawValue) }
                            }
                            try staging.rename(to: FilePath(root: nil, components: name), relativeTo: directory)
                        }
                    } catch {
                        switch unsafe staging.withPlatformString({ name -> Errno? in unsafe unlinkat(directory.rawValue, name, 0) == 0 ? nil : Errno(rawValue: errno) }) {
                        case nil, .some(.noSuchFileOrDirectory): throw error
                        case let cleanup?: throw .combined(error, FileError(.system(cleanup, at: staged)))
                        }
                    }
                    do throws(Errno) {
                        switch durability {
                        case .atomic, .content: break
                        case .contentAndDirectory:
                            _ = try fileCall(retryingInterrupts: true) { fsync(directory.rawValue) }
                            _ = try fileCall(retryingInterrupts: true) { fcntl(file.rawValue, F_FULLFSYNC) }
                        }
                    } catch { throw FileError(.replacementCommitted(self, error)) }
                }
            }
        default: throw FileError(.invalidPath(self))
        }
    }

    public static func withTemporaryDirectory<Value>(prefix: String? = nil, _ body: (URL) async throws(FileError) -> Value) async throws(FileError) -> Value {
        try await withTemporaryDirectory(prefix: prefix, failing: { error in error }, combine: FileError.combined, body)
    }

    public static func withTemporaryDirectory<Value, Failure: Error>(
        prefix: String? = nil, failing mapFailure: (FileError) -> Failure, combine: (Failure, Failure) -> Failure, _ body: (URL) async throws(Failure) -> Value
    ) async throws(Failure) -> Value {
        let name = prefix.map { prefix in "\(prefix)-\(UUID().uuidString)" } ?? UUID().uuidString
        let directory = Self.temporaryDirectory.appending(component: name, directoryHint: .isDirectory)
        let mapped = { (operation: () throws(FileError) -> Void) throws(Failure) in
            do throws(FileError) { try operation() } catch { throw mapFailure(error) }
        }
        try mapped {
            try FileError.catching {
                try FileManager.default.createDirectory(at: Self.temporaryDirectory, withIntermediateDirectories: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
            }
        }
        return try await AggregateError<Failure>.withCleanup(
            { () async throws(Failure) in try await body(directory) },
            cleanup: { () async throws(Failure) in try mapped { _ = try FileError.ifPresent(directory) { try FileManager.default.removeItem(at: directory) } } }, combine: combine)
    }

    @discardableResult public func trash() throws(FileError) -> URL? {
        try FileError.catching {
            var resulting: NSURL?
            try unsafe FileManager.default.trashItem(at: self, resultingItemURL: &resulting)
            return resulting as URL?
        }
    }
}

extension FileDescriptor {
    fileprivate func flushContent() throws(Errno) {
        do throws(Errno) { _ = try fileCall(retryingInterrupts: true) { fcntl(rawValue, F_FULLFSYNC) } } catch  where error == .notSupported || error == .invalidArgument {
            _ = try fileCall(retryingInterrupts: true) { fsync(rawValue) }
        }
    }
}
