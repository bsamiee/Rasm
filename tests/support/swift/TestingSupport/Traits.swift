package import Foundation
internal import Metal
package import Testing

// --- [SERVICES] ------------------------------------------------------------------------

package struct TemporaryDirectory: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal package static var current: URL?

    private let root: URL

    package var isRecursive: Bool { true }

    fileprivate init(root: URL) { self.root = root }

    package func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        let folder = root.appending(component: UUID().uuidString, directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { do { try FileManager.default.removeItem(at: folder) } catch { Issue.record(error) } }
        try await Self.$current.withValue(folder) { try await body() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == TemporaryDirectory {
    package static var temporaryDirectory: Self { Self(root: FileManager.default.temporaryDirectory) }

    package static var socketDirectory: Self { Self(root: URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}

extension Trait where Self == ConditionTrait {
    package static var metal4: Self { .enabled(if: MTLCreateSystemDefaultDevice()?.supportsFamily(.metal4) ?? false, "Requires a Metal 4 GPU") }
}
