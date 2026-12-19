internal import Algorithms
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [MODELS] --------------------------------------------------------------------------

struct ImageRecord: Sendable {
    let bytes: [UInt8]
    let reads: [any MTLTexture]

    init<T: BitwiseCopyable>(_ parameters: T, attaching resources: [(WritableKeyPath<T, TextureTableHandle>, (any MTLTexture)?)] = [], prefixed: Bool = true, followedBy records: [Self] = []) {
        let record = ImageGPU.attach(parameters, resources)
        self.init(withUnsafeBytes(of: record) { bytes in unsafe Array(bytes) }, reads: resources.compactMap(\.1), prefixed: prefixed, followedBy: records)
    }

    init(followedBy records: [Self] = []) { self.init([], reads: [], prefixed: true, followedBy: records) }

    private init(_ payload: [UInt8], reads resources: [any MTLTexture], prefixed: Bool, followedBy records: [Self]) {
        let alignment = MemoryLayout<ImageStepHeader>.stride
        let padding = (alignment - payload.count % alignment) % alignment
        let stride = records.reduce((prefixed ? alignment : 0) + payload.count + padding) { length, record in length + record.bytes.count }
        var bytes: [UInt8] = prefixed ? withUnsafeBytes(of: ImageStepHeader(stride: UInt32(stride), reserved: (0, 0, 0))) { value in unsafe Array(value) } : []
        bytes.reserveCapacity(stride)
        bytes.append(contentsOf: payload)
        bytes.append(contentsOf: repeatElement(0, count: padding))
        bytes.append(contentsOf: records.lazy.flatMap(\.bytes))
        self.bytes = bytes
        reads = resources + records.lazy.flatMap(\.reads)
    }
}

public struct ImageColorProgram: Sendable {
    private let pipeline: any MTLComputePipelineState
    private let records: any MTLBuffer
    private let reads: [any MTLTexture]

    public init(_ steps: [ImageColorStep], using renderer: Renderer, alpha: Alpha = .premultiplied, outputAlpha: Alpha? = nil) async throws(RenderingError) {
        try RenderingError.require(!steps.isEmpty, .parameters)
        let encoded = try Self.convertingAlpha(in: steps, from: alpha, to: outputAlpha ?? alpha).map { step throws(RenderingError) in try step.encode() }
        let inputs = Array(encoded.flatMap(\.record.reads).uniqued(on: { ObjectIdentifier($0) }))
        try RenderingError.require(inputs.allSatisfy { texture in texture.device === renderer.device }, .sameDevice)
        let library = try renderer.pipelineLibrary()
        let functions = encoded.map(\.function)
        pipeline = try await library.colorPrograms.value(for: functions) { Task { await Result { () async throws(RenderingError) in try await Self.link(functions, using: library) } } }
        records = try renderer.device.buffer(copying: encoded.flatMap(\.record.bytes).span)
        reads = inputs
    }

    public enum Alpha: Sendable { case premultiplied, straight }

    private static func convertingAlpha(in steps: [ImageColorStep], from input: Alpha, to output: Alpha) -> [ImageColorStep] {
        let program = steps.map { step in
            let (input, output) = step.association
            return (step: Optional.some(step), input: input, output: output)
        }
        return ([(nil, input, input)] + program + [(nil, output, output)]).adjacentPairs().flatMap { previous, next in
            let conversion: [ImageColorStep] =
                switch (previous.output, next.input) {
                case (.premultiplied, .straight): [.unpremultiply]
                case (.straight, .premultiplied): [.premultiply]
                default: []
                }
            return conversion + (next.step.map { [$0] } ?? [])
        }
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        try ImageGPU.requireDisjoint(reads, from: target)
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        let indirect = reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        return Pass(pipeline: pipeline, bindings: Pass.bindings([target, source], buffers: [.buffer(records, accesses: indirect), ImageGPU.origin]), grid: .threads(extent))
    }

    private static func link(_ functions: [String], using library: PipelineLibrary) async throws(RenderingError) -> any MTLComputePipelineState {
        let advance = "next_step"
        let position = MTLFunctionStitchingInputNode(argumentIndex: 1)
        let extent = MTLFunctionStitchingInputNode(argumentIndex: 2)
        let record = MTLFunctionStitchingInputNode(argumentIndex: 3)
        let color = MTLFunctionStitchingInputNode(argumentIndex: 0)
        let first = MTLFunctionStitchingFunctionNode(name: functions[0], arguments: [color, position, extent, record], controlDependencies: [])
        let stages = functions.dropFirst().lazy.reductions((nodes: [first], color: first, record: record as any MTLFunctionStitchingNode)) { stage, function in
            let next = MTLFunctionStitchingFunctionNode(name: advance, arguments: [stage.record], controlDependencies: [])
            let applied = MTLFunctionStitchingFunctionNode(name: function, arguments: [stage.color, position, extent, next], controlDependencies: [])
            return ([next, applied], applied, next)
        }
        let nodes = Array(stages.flatMap(\.nodes))
        let graph = MTLFunctionStitchingGraph(functionName: "color_run", nodes: nodes, outputNode: nodes.last, attributes: [])
        return try await library.stitchedComputePipeline(
            graph: graph, functions: Array((functions + (functions.count > 1 ? [advance] : [])).uniqued()), linkedTo: "color_program", label: "Image color program",
            reflection: [.bindingInfo, .bufferTypeInfo])
    }
}

extension ImageColorStep {
    fileprivate var association: (input: ImageColorProgram.Alpha, output: ImageColorProgram.Alpha) {
        switch self {
        case .premultiply: (.straight, .premultiplied)
        case .unpremultiply: (.premultiplied, .straight)
        case .difference, .contours, .isolation, .photonNoise, .grain, .damage, .snow, .brightPass, .pullIllumination, .pullCoverage: (.premultiplied, .premultiplied)
        default: (.straight, .straight)
        }
    }
}
