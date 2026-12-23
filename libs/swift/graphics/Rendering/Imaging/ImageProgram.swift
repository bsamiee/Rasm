internal import Algorithms
@unsafe @preconcurrency public import Metal
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct ImageRecord: Sendable {
    let bytes: [UInt8]
    let reads: [any MTLTexture]

    init(followedBy records: [Self] = []) { self.init((), followedBy: records) }

    init<T: BitwiseCopyable>(_ parameters: T, attaching resources: [(WritableKeyPath<T, TextureTableHandle>, (any MTLTexture)?)] = [], prefixed: Bool = true, followedBy records: [Self] = []) {
        let alignment = MemoryLayout<ImageStepHeader>.stride
        let padding = (alignment - MemoryLayout<T>.size % alignment) % alignment
        let stride = records.reduce((prefixed ? alignment : 0) + MemoryLayout<T>.size + padding) { total, record in total + record.bytes.count }
        var bytes: [UInt8] = prefixed ? withUnsafeBytes(of: ImageStepHeader(stride: UInt32(stride), reserved: (0, 0, 0))) { header in unsafe Array(header) } : []
        bytes.reserveCapacity(stride)
        withUnsafeBytes(of: ImageGPU.attach(parameters, resources)) { payload in unsafe bytes.append(contentsOf: payload) }
        bytes.append(contentsOf: repeatElement(0, count: padding))
        bytes.append(contentsOf: records.lazy.flatMap(\.bytes))
        self.bytes = bytes
        reads = resources.compactMap(\.1) + records.lazy.flatMap(\.reads)
    }
}

public struct ImageColorProgram: Sendable {
    public enum Alpha: Sendable { case premultiplied, straight }

    public enum Linkage: Sendable { case stitched, table }

    private let pipeline: any MTLComputePipelineState
    private let reads: [any MTLTexture]
    private let buffers: [Pass.Argument?]

    public init(_ steps: [ImageColorStep], using renderer: Renderer, alpha: Alpha = .premultiplied, outputAlpha: Alpha? = nil, linkage: Linkage = .stitched) async throws(RenderingError) {
        try RenderingError.require(!steps.isEmpty, .parameters)
        let encoded = try Self.convertingAlpha(in: steps.flatMap(\.stages), from: alpha, to: outputAlpha ?? alpha).map { step throws(RenderingError) in try step.encode() }
        let inputs = Array(encoded.lazy.flatMap(\.record.reads).uniqued(on: { ObjectIdentifier($0) }))
        try RenderingError.require(inputs.allSatisfy { texture in texture.device === renderer.device }, .sameDevice)
        let library = try renderer.pipelineLibrary()
        let functions = encoded.map(\.function)
        let linked: (pipeline: any MTLComputePipelineState, calls: [Pass.Argument]) =
            switch linkage {
            case .stitched: (try await library.colorPrograms.value(for: functions) { Task { await Result { () async throws(RenderingError) in try await Self.link(functions, using: library) } } }, [])
            case .table: try await Self.tabulate(functions, using: library)
            }
        let records = try renderer.device.buffer(copying: encoded.flatMap(\.record.bytes).span)
        let accesses = inputs.map { PassResourceUsage(resource: $0, access: .read(stages: .dispatch)) }
        pipeline = linked.pipeline
        reads = inputs
        buffers = [.buffer(records, accesses: accesses), ImageGPU.origin] + linked.calls
    }

    private static func convertingAlpha(in steps: [ImageColorStep], from input: Alpha, to output: Alpha) -> [ImageColorStep] {
        let previous = chain(CollectionOfOne(input), steps.lazy.map(\.association.output))
        let following = chain(steps.lazy.map(Optional.some), CollectionOfOne(nil))
        return zip(previous, following).flatMap { from, step -> [ImageColorStep] in
            let to = step?.association.input ?? output
            let conversion: ImageColorStep? = from == to ? nil : to == .straight ? .unpremultiply : .premultiply
            return [conversion, step].compactMap(\.self)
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

    private static func tabulate(_ functions: [String], using library: PipelineLibrary) async throws(RenderingError) -> (pipeline: any MTLComputePipelineState, calls: [Pass.Argument]) {
        let entries = Set(functions).sorted()
        let pipeline = try await library.computePipeline(functionName: "color_program_table", linkage: .staticFunctions(entries), reflection: PipelineLibrary.bindingReflection)
        let descriptor = MTLVisibleFunctionTableDescriptor()
        descriptor.functionCount = entries.count
        switch pipeline.makeVisibleFunctionTable(descriptor: descriptor) {
        case let table?:
            let handles = try entries.map { name throws(RenderingError) -> any MTLFunctionHandle in
                switch pipeline.functionHandle(withName: name) {
                case let handle?: handle
                case nil: throw .init(.functionNotFound([name]))
                }
            }
            table.setFunctions(handles, range: handles.indices)
            let order = functions.map { name in UInt32(entries.partitioningIndex { $0 >= name }) }
            return (pipeline, [.visibleFunctionTable(table), .value(UInt32(order.count)), .array(order)])
        case nil: throw .init(.unavailable(.visibleFunctionTable))
        }
    }

    public func pass(from source: any MTLTexture, into target: any MTLTexture) throws(RenderingError) -> Pass {
        try ImageGPU.match([source], target)
        try ImageGPU.requireDisjoint(reads, from: target)
        let extent = MTLSize(width: target.width, height: target.height, depth: 1)
        return Pass(pipeline: pipeline, bindings: Pass.bindings([target, source], buffers: buffers), grid: .threads(extent))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
