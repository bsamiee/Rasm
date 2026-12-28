internal import Algorithms
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct ImageRecord: Sendable {
    let bytes: [UInt8]
    let reads: [any MTLTexture]

    init(followedBy records: [Self] = []) { self.init((), followedBy: records) }

    init<T: BitwiseCopyable>(packing values: [T]) {
        self.bytes = values.withUnsafeBytes { unsafe Array($0) }
        self.reads = []
    }

    init<T: BitwiseCopyable>(
        _ parameters: T, attaching resources: [(WritableKeyPath<T, metal_table_texture>, (any MTLTexture)?)] = [], reading held: [any MTLTexture] = [], prefixed: Bool = true,
        followedBy records: [Self] = []
    ) {
        let alignment = MemoryLayout<metal_step_header>.stride
        let padding = (alignment - MemoryLayout<T>.size % alignment) % alignment
        let stride = records.reduce((prefixed ? alignment : 0) + MemoryLayout<T>.size + padding) { total, record in total + record.bytes.count }
        var bytes: [UInt8] = prefixed ? withUnsafeBytes(of: metal_step_header(stride: UInt32(stride), reserved: (0, 0, 0))) { header in unsafe Array(header) } : []
        bytes.reserveCapacity(stride)
        withUnsafeBytes(of: ImageGPU.attach(parameters, resources)) { payload in unsafe bytes.append(contentsOf: payload) }
        bytes.append(contentsOf: repeatElement(0, count: padding))
        bytes.append(contentsOf: records.lazy.flatMap(\.bytes))
        self.bytes = bytes
        reads = resources.compactMap(\.1) + held + records.lazy.flatMap(\.reads)
    }
}

public struct ImageColorProgram: Sendable {
    public enum Alpha: Sendable { case premultiplied, straight }

    private let pipeline: any MTLComputePipelineState
    private let reads: [any MTLTexture]
    private let buffers: [Pass.Argument?]

    public init(_ steps: [ImageColorStep], using renderer: Renderer, alpha: Alpha = .premultiplied, outputAlpha: Alpha? = nil) async throws(RenderingError) {
        let encoded = Self.convertingAlpha(in: steps.flatMap(\.stages), from: alpha, to: outputAlpha ?? alpha)
        let library = try renderer.pipelineLibrary(bundle: .imaging)
        let functions = encoded.map(\.function)
        try RenderingError.require(!functions.isEmpty, .parameters)
        let linked = try await library.colorPrograms.value(for: functions) { () async throws(RenderingError) in try await Self.link(functions, using: library) }
        try self.init(encoded, linked: linked, on: renderer.device)
    }

    public init(prepared steps: [ImageColorStep], using renderer: Renderer, alpha: Alpha = .premultiplied, outputAlpha: Alpha? = nil) throws(RenderingError) {
        let encoded = Self.convertingAlpha(in: steps.flatMap(\.stages), from: alpha, to: outputAlpha ?? alpha)
        let library = try renderer.pipelineLibrary(bundle: .imaging)
        let functions = encoded.map(\.function)
        try RenderingError.require(!functions.isEmpty, .parameters)
        switch try library.colorPrograms.ready(for: functions, compile: { () async throws(RenderingError) in try await Self.link(functions, using: library) }) {
        case let linked?: try self.init(encoded, linked: linked, on: renderer.device)
        case nil: throw .unmet(.preparedPipeline(functions.joined(separator: "+")))
        }
    }

    private init(_ encoded: [ImageColorStep.Stage], linked: any MTLComputePipelineState, on device: any MTLDevice) throws(RenderingError) {
        let inputs = Array(encoded.lazy.flatMap(\.record.reads).uniqued(on: { ObjectIdentifier($0) }))
        try RenderingError.require(inputs.allSatisfy { texture in texture.device === device }, .sameDevice)
        let records = try device.buffer(copying: encoded.flatMap(\.record.bytes).span)
        let accesses = inputs.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        pipeline = linked
        reads = inputs
        buffers = [.buffer(records, accesses: accesses)]
    }

    private static func convertingAlpha(in stages: [ImageColorStep.Stage], from input: Alpha, to output: Alpha) -> [ImageColorStep.Stage] {
        let previous = chain(CollectionOfOne(input), stages.lazy.map(\.alpha.output))
        let following = chain(stages.lazy.map(Optional.some), CollectionOfOne(nil))
        return zip(previous, following).flatMap { from, stage -> [ImageColorStep.Stage] in
            let to = stage?.alpha.input ?? output
            let conversion: ImageColorStep? = from == to ? nil : to == .straight ? .unpremultiply : .premultiply
            return (conversion?.stages ?? []) + [stage].compactMap(\.self)
        }
    }

    private static func link(_ functions: [String], using library: PipelineLibrary) async throws(RenderingError) -> any MTLComputePipelineState {
        let position = MTLFunctionStitchingInputNode(argumentIndex: 1)
        let extent = MTLFunctionStitchingInputNode(argumentIndex: 2)
        let record: any MTLFunctionStitchingNode = MTLFunctionStitchingInputNode(argumentIndex: 3)
        let color = MTLFunctionStitchingInputNode(argumentIndex: 0)
        let first = MTLFunctionStitchingFunctionNode(name: functions[0], arguments: [color, position, extent, record], controlDependencies: [])
        let stages = functions.dropFirst().lazy.reductions((nodes: [first], color: first, record: record)) { stage, function in
            let next = MTLFunctionStitchingFunctionNode(name: "next_step", arguments: [stage.record], controlDependencies: [])
            let applied = MTLFunctionStitchingFunctionNode(name: function, arguments: [stage.color, position, extent, next], controlDependencies: [])
            return ([next, applied], applied, next)
        }
        let nodes = Array(stages.flatMap(\.nodes))
        let graph = MTLFunctionStitchingGraph(functionName: "color_run", nodes: nodes.dropLast(), outputNode: nodes.last, attributes: [])
        return try await library.stitchedComputePipeline(
            graph: graph, functions: Array(nodes.lazy.map(\.name).uniqued()), linkedTo: "color_program", label: "Image color program", reflection: PipelineLibrary.bindingReflection)
    }

    public func passes(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> [Pass] {
        try ImageGPU.match([source], target)
        try ImageGPU.requireDisjoint(reads, from: target)
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return [Pass(pipeline: pipeline, bindings: Pass.bindings([target, source], buffers: buffers), grid: .threads(extent))]
    }
}
