internal import Files
package import Foundation
package import Metal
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

package struct MetalDevice: TestTrait, SuiteTrait {
    private static let devices = MTLCopyAllDevices()
    fileprivate let comment: Comment?
    fileprivate let supports: @Sendable (any MTLDevice) -> Bool

    package var isRecursive: Bool { true }

    package static var current: any MTLDevice { get throws { try #require(Test.current.flatMap(device(for:))) } }

    package func prepare(for test: Test) async throws { try await ConditionTrait.enabled(if: Self.device(for: test) != nil, comment, sourceLocation: test.sourceLocation).prepare(for: test) }

    private static func device(for test: Test) -> (any MTLDevice)? {
        let requirements = test.traits.compactMap { $0 as? Self }
        return requirements.isEmpty ? nil : devices.first { device in requirements.allSatisfy { $0.supports(device) } }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == TemporaryDirectory {
    package static var temporaryDirectory: Self { Self(root: .temporaryDirectory) }

    package static var socketDirectory: Self { Self(root: URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}

extension Trait where Self == MetalDevice {
    package static var metal4: Self { .metal("Requires Metal 4") { $0.supportsFamily(.metal4) } }

    package static func metal(_ comment: Comment? = nil, supporting requirement: @escaping @Sendable (any MTLDevice) -> Bool) -> Self { Self(comment: comment, supports: requirement) }
}
