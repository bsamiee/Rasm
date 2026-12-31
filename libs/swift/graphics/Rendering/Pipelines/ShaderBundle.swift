public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct ShaderBundle: Hashable, Sendable {
    static let rendering = Self(.module, digest: shaderInterfaceDigest)

    public let resources: Bundle
    public let digest: UInt64?

    public init(_ resources: Bundle, digest: UInt64? = nil) {
        self.resources = resources
        self.digest = digest
    }

    static func refusal(of functionNames: some Sequence<String>, for digest: UInt64?) -> RenderingError.Requirement? {
        let host = digest.map { digest in "layout_" + String(repeating: "0", count: min(digest.leadingZeroBitCount / 4, 15)) + String(digest, radix: 16) }
        let library = functionNames.filter { $0.hasPrefix("layout_") }.sorted()
        return (host.map(library.contains) ?? library.isEmpty) ? nil : .shaderLayout(host: host, library: library)
    }
}
