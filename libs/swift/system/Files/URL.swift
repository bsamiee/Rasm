internal import Darwin
package import Errors
package import Foundation
package import System

// --- [OPERATIONS] ----------------------------------------------------------------------

extension URL {
    package var filePath: FilePath {
        FilePath(self) ?? FilePath(path(percentEncoded: false))
    }

    package func ifPresent<Value, Failure: Error>(_ read: () throws(Failure) -> Value) throws(Failure) -> Value? {
        do {
            return try read()
        } catch {
            return switch error as any Error {
                case CocoaError.fileNoSuchFile, CocoaError.fileReadNoSuchFile, .noSuchFileOrDirectory as Errno: nil
                default: throw error
            }
        }
    }

    package func canonical() throws(Errno) -> URL {
        guard let resolved = unsafe realpath(path(percentEncoded: false), nil) else { throw Errno(rawValue: errno) }
        defer { unsafe free(resolved) }
        return URL(filePath: unsafe String(cString: resolved))
    }

    package func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite) throws(DomainError<FileReason>) {
        let directory = deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw DomainError<FileReason>(file: directory, error)
        }
        let stagingPath = directory.appending(component: ".\(UUID().uuidString).tmp").filePath
        let owned = try openStagingDescriptor(at: stagingPath, permissions: permissions)
        do {
            try owned.closing { descriptor in
                try descriptor.writeAll(data)
                guard fchmod(descriptor.rawValue, permissions.rawValue) == 0 else { throw Errno(rawValue: errno) }
                guard
                    fcntl(descriptor.rawValue, F_FULLFSYNC) != -1
                        || ([.notSupported, .invalidArgument].contains(Errno(rawValue: errno)) && fsync(descriptor.rawValue) == 0)
                else { throw Errno(rawValue: errno) }
            }
            try stagingPath.rename(to: filePath)
        } catch {
            let cleanup = unsafe stagingPath.withPlatformString { path -> Errno? in
                unsafe unlink(path) == 0 ? nil : Errno(rawValue: errno)
            }
            if let cleanup, cleanup != .noSuchFileOrDirectory {
                throw DomainError<FileReason>(file: self, AggregateError<any Error>(first: error, remaining: [DomainError<FileReason>(file: stagingPath.url, cleanup)]))
            }
            throw DomainError<FileReason>(file: self, error)
        }
    }

    private func openStagingDescriptor(at stagingPath: FilePath, permissions: FilePermissions) throws(DomainError<FileReason>) -> OwnedFileDescriptor {
        do {
            return OwnedFileDescriptor(
                try FileDescriptor.open(stagingPath, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: permissions)
            )
        } catch {
            throw DomainError<FileReason>(file: self, error)
        }
    }

    package static func withTemporaryDirectory<Value>(
        prefix: String? = nil,
        _ body: (URL) async throws -> Value,
    ) async throws -> Value {
        let name = prefix.map { prefix in "\(prefix)-\(UUID().uuidString)" } ?? UUID().uuidString
        let directory = Self.temporaryDirectory.appending(component: name, directoryHint: .isDirectory)
        do {
            try FileManager.default.createDirectory(at: Self.temporaryDirectory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: false,
                attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue],
            )
        } catch {
            throw DomainError<FileReason>(file: directory, error)
        }
        return try await AggregateError.withCleanup(
            { try await body(directory) },
            cleanup: {
                do { _ = try directory.ifPresent { try FileManager.default.removeItem(at: directory) } } catch { throw DomainError<FileReason>(file: directory, error) }
            },
        )
    }

    package func trash() throws(DomainError<FileReason>) {
        do {
            try unsafe FileManager.default.trashItem(at: self, resultingItemURL: nil)
        } catch {
            throw DomainError<FileReason>(file: self, error)
        }
    }
}
