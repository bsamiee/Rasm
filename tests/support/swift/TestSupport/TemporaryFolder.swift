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
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        try await Result { try await body(Self(url: folder)) }.get { try folder.remove() }
    }

    package static func waitForFile(at url: URL) async throws {
        let directory = try FileDescriptor.open(url.deletingLastPathComponent().localPath, .readOnly, options: [.directory, .closeOnExec])
        let watch = OwnedFileDescriptor(directory).watch(.written)
        defer { await watch.end() }
        try await waitForFile(at: url, changes: watch.changes)
    }

    static func waitForFile(at url: URL, changes: sending some AsyncSequence) async throws {
        let found = try await changes.first { _ in try url.contents() != nil }
        try Task.checkCancellation()
        switch found {
        case .some: ()
        case nil: throw Errno.noSuchFileOrDirectory
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == Scoped<TemporaryFolder> {
    public static var temporaryFolder: Self { Self(.temporaryDirectory) }
    public static var socketFolder: Self { Self(URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}
