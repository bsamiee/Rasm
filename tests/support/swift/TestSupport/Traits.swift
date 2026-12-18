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

package enum MetalDevice {
    private static let devices = MTLCopyAllDevices()

    package static var current: any MTLDevice { get throws { try supporting { _ in true } } }

    package static func supporting(_ requirement: (any MTLDevice) -> Bool, sourceLocation: SourceLocation = #_sourceLocation) throws -> any MTLDevice {
        try #require(devices.first { $0.supportsFamily(.metal4) && requirement($0) }, "Requires a Metal 4 device meeting the test's capability", sourceLocation: sourceLocation)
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

extension Trait where Self == Tag.List {
    package static var metal4: Self { .tags(.metal) }
}
