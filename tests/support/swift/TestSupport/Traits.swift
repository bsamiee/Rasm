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
        let (outcome, removed) = try await root.withTemporaryDirectory { folder in
            try Task.checkCancellation()
            try await Self.$current.withValue(folder) { try await body() }
        }
        switch removed {
        case let failure?: Issue.record(failure, "Could not remove the test directory", sourceLocation: test.sourceLocation)
        case nil: ()
        }
        try outcome.get()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == TemporaryDirectory { package static var socketDirectory: Self { Self(root: URL(filePath: "/tmp", directoryHint: .isDirectory)) } }
