internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import VectorLayout

// --- [TYPES] ---------------------------------------------------------------------------

public enum ComputeLinkage: Hashable, Sendable {
    case unlinked
    case staticFunctions([String])
    case binaryFunctions([String])

    var functions: [String] {
        switch self {
        case .unlinked: []
        case .staticFunctions(let names), .binaryFunctions(let names): names
        }
    }
}

@MemberwiseInit(.public) public struct ComputeRequest: Hashable, Sendable {
    @Init(label: "_") public var function: String
    public var constants: FunctionConstants = [:]
    public var linkage: ComputeLinkage = .unlinked
    public var supportsIndirectCommands: Bool = false
    public var reflects: Bool = true
}

@MemberwiseInit(.public) public struct RenderRequest: Hashable, Sendable {
    public enum Stages: Hashable, Sendable {
        case vertex(String)
        case mesh(String, object: String? = nil)
        case tile(String)

        var functions: [String] {
            switch self {
            case .vertex(let name), .tile(let name), .mesh(let name, nil): [name]
            case .mesh(let name, let object?): [object, name]
            }
        }
    }

    public struct Attachment: Hashable, Sendable {
        public static let unspecialized = Self(.unspecialized, blend: .unspecialized, writeMask: .unspecialized)

        public var format: MTLPixelFormat
        public var blend: PipelineBlendMode
        private var channels: UInt

        public init(_ format: MTLPixelFormat, blend: PipelineBlendMode = .disabled, writeMask: MTLColorWriteMask = .all) {
            self.format = format
            self.blend = blend
            channels = writeMask.rawValue
        }

        public var writeMask: MTLColorWriteMask {
            get { MTLColorWriteMask(rawValue: channels) }
            set { channels = newValue.rawValue }
        }
    }

    @Init(label: "_") public var stages: Stages
    public var fragment: String? = nil
    public var attachments: [Attachment]
    public var constants: FunctionConstants = [:]
    public var geometryConstants: FunctionConstants? = nil
    public var sampleCount: Int = 1
    public var topology: MTLPrimitiveTopologyClass = .unspecified
    public var amplification: Int = 1
    public var coversByAlpha: Bool = false
    public var writesOpaqueAlpha: Bool = false
    public var isRasterized: Bool = true
    public var mapsAttachments: Bool = false
    public var supportsIndirectCommands: Bool = false
    public var reflects: Bool = true

    var functions: [String] { stages.functions + [fragment].compactMap(\.self) }
    var label: String { functions.joined(separator: "+") }
}

// --- [VECTOR] --------------------------------------------------------------------------

extension ComputeRequest {
    public static func vector(_ kind: vector_resolve_kind) -> Self {
        switch kind {
        case .plain: Self("vector_resolve_plain")
        case .masked: Self("vector_resolve_masked")
        case .nested: Self("vector_resolve_nested")
        }
    }
}

extension RenderRequest {
    public static func vector(into attachments: [Attachment], sampleCount: Int = 1) -> Self {
        Self(.vertex("vector_quad_vertex"), fragment: "vector_resolve_fragment", attachments: attachments, sampleCount: sampleCount)
    }
}
