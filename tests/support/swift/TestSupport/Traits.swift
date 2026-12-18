internal import Files
package import Foundation
package import Metal
package import Testing

// --- [SERVICES] ------------------------------------------------------------------------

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
            }, { folder in
                try Task.checkCancellation()
                try await Self.$current.withValue(folder) { try await body() }
            })
    }
}

package final class MetalDevice: TestTrait, SuiteTrait, TestScoping {
    @TaskLocal private static var selected: (any MTLDevice)?

    private static let devices = MTLCopyAllDevices().filter { $0.supportsFamily(.metal4) }
    private let capability: Comment?
    private let supports: @Sendable (any MTLDevice) -> Bool

    fileprivate init(_ capability: Comment? = nil, supporting supports: @escaping @Sendable (any MTLDevice) -> Bool = { _ in true }) {
        self.capability = capability
        self.supports = supports
    }

    package var isRecursive: Bool { true }

    package static var current: any MTLDevice {
        get throws { try #require(selected, "Requires a scoped Metal device", sourceLocation: Test.current?.sourceLocation ?? #Testing::sourceLocation) }
    }

    package func scopeProvider(for test: Test, testCase: Test.Case?) -> MetalDevice? {
        testCase != nil && test.traits.lazy.compactMap({ $0 as? MetalDevice }).first === self ? self : nil
    }

    package func provideScope(for test: Test, testCase _: Test.Case?, performing body: @concurrent @Sendable () async throws -> Void) async throws {
        let requirements = test.traits.compactMap { $0 as? MetalDevice }
        let compatible = Self.devices.first { device in requirements.allSatisfy { $0.supports(device) } }
        let features = requirements.compactMap { $0.capability?.rawValue }
        let reason: Comment = features.isEmpty ? "Requires a Metal 4 device" : "Requires a Metal 4 device supporting \(features.joined(separator: ", "))"
        let device = try #require(compatible, reason, sourceLocation: test.sourceLocation)
        try await Self.$selected.withValue(device) { try await body() }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Trait where Self == TemporaryDirectory {
    package static var temporaryDirectory: Self { Self(root: .temporaryDirectory) }

    package static var socketDirectory: Self { Self(root: URL(filePath: "/tmp", directoryHint: .isDirectory)) }
}

extension Tag {
    @Tag package static var metal: Self
}

extension Trait where Self == MetalDevice {
    package static var metal4: Self { Self() }

    package static func metal4(_ capability: Comment, supporting supports: @escaping @Sendable (any MTLDevice) -> Bool) -> Self {
        Self(capability, supporting: supports)
    }
}
