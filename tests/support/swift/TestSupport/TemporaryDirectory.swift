public import Foundation
public import Testing

// --- [SERVICES] ------------------------------------------------------------------------

public struct TemporaryDirectory: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal public static var current: URL?

    private let root: URL

    public var isRecursive: Bool { true }

    fileprivate init(root: URL) { self.root = root }

    public func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        let folder = root.appending(component: UUID().uuidString, directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) } }
        try await Self.$current.withValue(folder) { try await body() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == TemporaryDirectory {
    public static var temporaryDirectory: Self { Self(root: FileManager.default.temporaryDirectory) }

    public static var socketDirectory: Self { Self(root: URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}
