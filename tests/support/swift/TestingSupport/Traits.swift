internal import Files
package import Foundation
internal import Metal
package import TestSupport
package import Testing

// --- [SERVICES] ------------------------------------------------------------------------

package struct TemporaryDirectory: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal package static var current: URL?

    private let root: URL

    package var isRecursive: Bool { true }

    fileprivate init(root: URL) { self.root = root }

    package func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        try await root.withTemporaryDirectory(
            failing: { (error: FileError) -> any Error in error },
            combine: { primary, cleanup in
                Issue.record(cleanup)
                return primary
            }, { folder in try await Self.$current.withValue(folder) { try await body() } })
    }
}

package struct MetalDevice: TestTrait, SuiteTrait, TestScoping {
    private let selection: Result<any MTLDevice, MetalOracleError>

    package var isRecursive: Bool { true }

    fileprivate init(requirement: MetalRequirement) { selection = requirement.selection }

    package func prepare(for test: Test) async throws {
        switch selection {
        case .success: ()
        case .failure(let error): try await ConditionTrait.disabled(Comment(rawValue: error.localizedDescription), sourceLocation: test.sourceLocation).prepare(for: test)
        }
    }

    package func provideScope(for _: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        try await MetalRequirement.$selected.withValue(selection.get()) { try await body() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == TemporaryDirectory {
    package static var temporaryDirectory: Self { Self(root: FileManager.default.temporaryDirectory) }

    package static var socketDirectory: Self { Self(root: URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}

extension Trait where Self == MetalDevice {
    package static var metal4: Self { Self(requirement: .metal4) }

    package static func metal(_ capabilities: MetalCapability...) -> Self { Self(requirement: MetalRequirement(capabilities)) }
}
