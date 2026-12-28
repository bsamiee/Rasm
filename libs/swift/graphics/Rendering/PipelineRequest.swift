internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FunctionLinkage: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Chain: Hashable, Sendable {
        public var name: String
        public var steps: [String]
        public var advance: String? = nil
        public var inputs: Int = 2

        var functions: [String] { Array((steps + [steps.count > 1 ? advance : nil].compactMap(\.self)).uniqued()) }

        var graph: MTLFunctionStitchingGraph {
            let given = (0..<inputs).map { index -> any MTLFunctionStitchingNode in MTLFunctionStitchingInputNode(argumentIndex: index) }
            func call(_ step: String, on value: any MTLFunctionStitchingNode, _ record: any MTLFunctionStitchingNode) -> MTLFunctionStitchingFunctionNode {
                let arguments: [any MTLFunctionStitchingNode] = [value] + given.dropFirst().dropLast() + [record]
                return MTLFunctionStitchingFunctionNode(name: step, arguments: arguments, controlDependencies: [])
            }
            let first = call(steps[0], on: given[0], given[inputs - 1])
            let links = steps.dropFirst().reductions((nodes: [first], value: first, record: given[inputs - 1])) { held, step in
                let moved = advance.map { function in MTLFunctionStitchingFunctionNode(name: function, arguments: [held.record], controlDependencies: []) }
                let record: any MTLFunctionStitchingNode = moved ?? held.record
                let applied = call(step, on: held.value, record)
                return (nodes: [moved, applied].compactMap(\.self), value: applied, record: record)
            }
            let nodes = links.flatMap(\.nodes)
            return MTLFunctionStitchingGraph(functionName: name, nodes: nodes.dropLast(), outputNode: nodes.last, attributes: [MTLFunctionStitchingAttributeAlwaysInline()])
        }
    }

    @Init(label: "_") public var functions: [String] = []
    public var chain: Chain? = nil

    var names: [String] { functions + (chain?.functions ?? []) }
}

@MemberwiseInit(.public) public struct ComputeRequest: Hashable, Sendable {
    @Init(label: "_") public var function: String
    public var constants: FunctionConstants = [:]
    public var linkage: FunctionLinkage = FunctionLinkage()
    public var binaryFunctions: [String] = []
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
    public var linkage: FunctionLinkage = FunctionLinkage()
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
