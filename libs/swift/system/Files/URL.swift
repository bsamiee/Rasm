import Darwin
import Encoding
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

    package func writeAtomically(_ data: Data, permissions: FilePermissions = .ownerReadWrite) throws(FileFailure) {
        let directory = deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            throw FileFailure(file: directory, error)
        }
        let stagingPath = directory.appending(component: ".\(UUID().uuidString).tmp").filePath
        let descriptor: FileDescriptor
        do {
            descriptor = try FileDescriptor.open(stagingPath, .writeOnly, options: [.create, .exclusiveCreate, .closeOnExec], permissions: permissions)
        } catch {
            throw FileFailure(file: self, error)
        }
        do {
            try descriptor.closing {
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
                throw FileFailure(file: self, AggregateError<any Error>(first: error, remaining: [FileFailure(file: stagingPath.url, cleanup)]))
            }
            throw FileFailure(file: self, error)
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
            throw FileFailure(file: directory, error)
        }
        let result = await Result { try await body(directory) }
        let removed: Result<Void, FileFailure> = Result {
            _ = try directory.ifPresent { try FileManager.default.removeItem(at: directory) }
        }
        .mapError { error in FileFailure(file: directory, error) }
        switch (result, removed) {
            case (.success(let value), .success): return value
            case (.success, .failure(let cleanup)): throw cleanup
            case (.failure(let failure), .success): throw failure
            case (.failure(let failure), .failure(let cleanup)): throw AggregateError(first: failure, remaining: [cleanup])
        }
    }

    package func trash() throws(FileFailure) {
        do {
            try unsafe FileManager.default.trashItem(at: self, resultingItemURL: nil)
        } catch {
            throw FileFailure(file: self, error)
        }
    }
}
