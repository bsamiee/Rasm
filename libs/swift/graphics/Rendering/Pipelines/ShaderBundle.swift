internal import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ShaderBundle: Hashable, Sendable {
    static let rendering = Self(.module, digest: shaderInterfaceDigest)

    @Init(label: "_") public let resources: Bundle
    @Init(default: nil) public let digest: UInt64?

    var archive: URL? { PipelineArchives.validatesShaders ? nil : resources.url(forResource: "default", withExtension: "mtl4archive") }

    static func refusal(of functionNames: some Collection<String>, for digest: UInt64?) -> RenderingError.Requirement? {
        let prefix = "layout_"
        let host = digest.map { prefix + Span(ofOne: $0.bigEndian).bytes.hexEncodedString() }
        let layouts = functionNames.lazy.filter { $0.hasPrefix(prefix) }
        return (host.map(functionNames.contains) ?? layouts.isEmpty) ? nil : .shaderLayout(host: host, library: layouts.sorted())
    }
}
