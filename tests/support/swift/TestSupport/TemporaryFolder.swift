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
        defer {
            do { try FileManager.default.removeItem(at: folder) } catch {
                Issue.record(error, "The folder of the case stayed", sourceLocation: Test.current?.sourceLocation ?? #Testing::sourceLocation)
            }
        }
        try await body(Self(url: folder))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == Scoped<TemporaryFolder> {
    public static var temporaryFolder: Self { Self(.temporaryDirectory) }
    public static var socketFolder: Self { Self(URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}
