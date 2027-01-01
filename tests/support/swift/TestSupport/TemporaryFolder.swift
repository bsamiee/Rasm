internal import Encoding
internal import Files
public import Foundation
public import System
public import Testing

// --- [TYPES] ---------------------------------------------------------------------------

public struct TemporaryFolder: CaseResource {
    public let url: URL

    public var path: FilePath { FilePath(url.path(percentEncoded: false)) }

    public static func provide(_ parent: URL, to body: @Sendable (Self) async throws -> Void) async throws {
        let folder = parent.appending(component: String(UInt64.random(in: .min ... .max), radix: 36), directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: FilePermissions.ownerReadWriteExecute.rawValue])
        try await Result { try await body(Self(url: folder)) }.get {
            do throws(FileError) { try folder.remove() } catch .cocoa(CocoaError.fileWriteNoPermission), .cocoa(CocoaError.fileReadNoPermission), .system(.permissionDenied, at: _) {
                try restoreAccess(to: folder)
                try folder.remove()
            }
        }
    }

    private static func restoreAccess(to url: URL) throws {
        switch try url.status(followingLinks: false)?.type {
        case .directory:
            try url.localPath.setPermissions(.ownerReadWriteExecute)
            try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil).forEach(restoreAccess)
        default: ()
        }
    }

    static func watchParent(of url: URL) throws -> (changes: AsyncStream<FileDescriptor.Changes>, end: @Sendable () async -> Void) {
        try OwnedFileDescriptor(FileDescriptor.open(url.deletingLastPathComponent().localPath, .readOnly, options: [.directory, .closeOnExec])).watch(.written)
    }

    package static func waitForFile(at url: URL) async throws {
        let watch = try watchParent(of: url)
        defer { await watch.end() }
        try await waitForFile(at: url, changes: watch.changes)
    }

    static func waitForFile(at url: URL, changes: sending some AsyncSequence) async throws {
        let found = try await changes.contains { _ in try url.status() != nil }
        try Task.checkCancellation()
        try Errno.require(found, .noSuchFileOrDirectory)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == Scoped<TemporaryFolder> {
    public static var temporaryFolder: Self { Self(.temporaryDirectory) }
    public static var socketFolder: Self { Self(URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}
