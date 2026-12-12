internal import Darwin
public import Encoding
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

    public func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite, durability: ReplacementDurability = .content) throws(DomainError<FileReason>) {
        try DomainError<FileReason>.catching(subject: path(percentEncoded: false)) {
            let path = FilePath(self)
            switch (path, path?.lastComponent) {
            case let (target?, name?) where name.kind == .regular:
                let parent = deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
                let directory = OwnedFileDescriptor(try FileDescriptor.open(target.removingLastComponent(), .readOnly, options: [.directory, .closeOnExec]))
                var committed = false
                do {
                    try directory.closing { directory in
                        let staging = FilePath(".\(UUID().uuidString).tmp")
                        let file = OwnedFileDescriptor(
                            try FileDescriptor.open(staging, relativeTo: directory, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: .ownerReadWrite))
                        try file.closing { file in
                            do {
                                _ = try file.writeAll(data)
                                _ = try fileCall { fchmod(file.rawValue, permissions.rawValue) }
                                switch durability {
                                case .atomic: break
                                case .content: try file.flushContent()
                                case .contentAndDirectory: _ = try fileCall(retryingInterrupts: true) { fsync(file.rawValue) }
                                }
                                try staging.rename(to: FilePath(root: nil, components: name), relativeTo: directory)
                            } catch {
                                let cleanup = unsafe staging.withPlatformString { name -> Errno? in unsafe unlinkat(directory.rawValue, name, 0) == 0 ? nil : Errno(rawValue: errno) }
                                switch cleanup {
                                case nil, .some(.noSuchFileOrDirectory): throw error
                                case let cleanup?: throw AggregateError<any Error>(first: error, remaining: [cleanup])
                                }
                            }
                            committed = true
                            switch durability {
                            case .atomic, .content: break
                            case .contentAndDirectory:
                                _ = try fileCall(retryingInterrupts: true) { fsync(directory.rawValue) }
                                _ = try fileCall(retryingInterrupts: true) { fcntl(file.rawValue, F_FULLFSYNC) }
                            }
                        }
                    }
                } catch  where committed { throw DomainError<FileReason>(file: self, reason: .replacementCommitted(error as NSError)) }
            default: throw Errno.invalidArgument
            }
        }
    }

    public static func withTemporaryDirectory<Value>(prefix: String? = nil, _ body: (URL) async throws -> Value) async throws -> Value {
        let name = prefix.map { prefix in "\(prefix)-\(UUID().uuidString)" } ?? UUID().uuidString
        let directory = Self.temporaryDirectory.appending(component: name, directoryHint: .isDirectory)
        try DomainError<FileReason>.catching(subject: directory.path(percentEncoded: false)) {
            try FileManager.default.createDirectory(at: Self.temporaryDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
        }
        return try await AggregateError.withCleanup(
            { try await body(directory) }, cleanup: { _ = try DomainError<FileReason>.ifPresent(directory) { try FileManager.default.removeItem(at: directory) } })
    }

    @discardableResult public func trash() throws(DomainError<FileReason>) -> URL? {
        try DomainError<FileReason>.catching(subject: path(percentEncoded: false)) {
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
