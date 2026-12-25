internal import Files
package import Foundation
package import Testing

// --- [TYPES] ---------------------------------------------------------------------------

package struct TemporaryDirectory: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal package static var current: URL?

    fileprivate let root: URL

    package var isRecursive: Bool { true }

    package func provideScope(for test: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        try Task.checkCancellation()
        try await root.withTemporaryDirectory(
            failing: { (error: FileError) -> any Error in error },
            combine: { primary, cleanup in
                Issue.record(cleanup, "Could not remove the test directory", sourceLocation: test.sourceLocation)
                return primary
            },
            { folder in
                try Task.checkCancellation()
                try await Self.$current.withValue(folder) { try await body() }
            })
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == TemporaryDirectory {
    package static var temporaryDirectory: Self { Self(root: .temporaryDirectory) }

    package static var socketDirectory: Self { Self(root: URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}
