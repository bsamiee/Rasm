public import Encoding
internal import ImagingLayout
internal import ShadingLayout
@unsafe @preconcurrency public import Metal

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

    public init(_ steps: [ImageColorStep], using renderer: Renderer, alpha: Alpha = .premultiplied) async throws(DomainError<MetalPipelineReason>) {
        try ImageGPU.require(!steps.isEmpty, "Color program", "Provide at least one color operation")
        let ordered: [ImageColorStep] =
            switch alpha {
            case .premultiplied: [.unpremultiply] + steps + [.premultiply]
            case .straight: steps
            }
        let encoded = try ordered.map { step throws(DomainError<MetalPipelineReason>) in try step.encode() }
        let inputs = encoded.flatMap(\.record.reads)
        try ImageGPU.require(inputs.allSatisfy { texture in texture.device === renderer.device }, "Color program", "Lookup textures must belong to the rendering device")
        let library = try renderer.pipelineLibrary()
        pipeline = try await Self.link(encoded.map(\.function), using: library)
        records = try ImageGPU.buffer(encoded.flatMap(\.record.bytes), on: renderer.device)
        reads = inputs
    }

    public enum Alpha: Sendable { case premultiplied, straight }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(DomainError<MetalPipelineReason>) -> Pass {
        try ImageGPU.match([source], target, "Color program")
        try ImageGPU.require(reads.allSatisfy { $0 !== target }, "Color program", "A lookup texture cannot also be the destination")
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        let indirect = reads.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        return Pass(pipeline: pipeline, bindings: ImageGPU.bindings([target, source], buffers: [.buffer(records, accesses: indirect), ImageGPU.origin]), grid: .threads(extent))
    }

    private static func link(_ functions: [String], using library: PipelineLibrary) async throws(DomainError<MetalPipelineReason>) -> any MTLComputePipelineState {
        let advance = "next_step"
        let position = MTLFunctionStitchingInputNode(argumentIndex: 1)
        let extent = MTLFunctionStitchingInputNode(argumentIndex: 2)
        let record = MTLFunctionStitchingInputNode(argumentIndex: 3)
        let color = MTLFunctionStitchingInputNode(argumentIndex: 0)
        let first = MTLFunctionStitchingFunctionNode(name: functions[0], arguments: [color, position, extent, record], controlDependencies: [])
        let stages = sequence(first: (nodes: [first], color: first, record: record as any MTLFunctionStitchingNode, index: 1)) { stage in
            let index = functions.indices.contains(stage.index) ? stage.index : nil
            return index.map { index in
                let next = MTLFunctionStitchingFunctionNode(name: advance, arguments: [stage.record], controlDependencies: [])
                let applied = MTLFunctionStitchingFunctionNode(name: functions[index], arguments: [stage.color, position, extent, next], controlDependencies: [])
                return ([next, applied], applied, next, index + 1)
            }
        }
        let nodes = stages.flatMap(\.nodes)
        let graph = MTLFunctionStitchingGraph(functionName: "color_run", nodes: nodes, outputNode: nodes.last, attributes: [])
        return try await library.stitchedComputePipeline(
            graph: graph, functions: Array(Set(functions + [advance])).sorted(), linkedTo: "color_program", label: "Image color program", reflection: [.bindingInfo, .bufferTypeInfo])
    }
}
