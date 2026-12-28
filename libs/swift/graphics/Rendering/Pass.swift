internal import Algorithms
internal import Encoding
@unsafe @preconcurrency public import Metal
public import MetalFX
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct Pass: Sendable {
    public enum Library: Sendable {
        case rendering
        case bundle(ShaderBundle)
        case pipeline(PipelineLibrary)
    }

    public enum Argument: Sendable {
        case textures([(any MTLTexture)?])
        case buffer(any MTLBuffer, offset: Int = 0, layout: RecordLayout? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = [])
        case sampler(any MTLSamplerState)
        case tensor(any MTLTensor)
        case accelerationStructure(any MTLAccelerationStructure, accesses: [PassResourceUsage]? = nil)
        case visibleFunctionTable(any MTLVisibleFunctionTable)
        case intersectionFunctionTable(any MTLIntersectionFunctionTable, accesses: [PassResourceUsage], samplers: [any MTLSamplerState] = [])
        case threadgroupMemory(Int)
        case bytes([UInt8], layout: RecordLayout? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = [])

        public static func value<Value: BitwiseCopyable>(_ value: Value, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = []) -> Self {
            .array([value], accesses: accesses, samplers: samplers)
        }

        public static func array<Element: BitwiseCopyable>(_ values: [Element], accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = []) -> Self {
            values.withUnsafeBytes { bytes in unsafe .bytes(Array(bytes), layout: RecordLayout(of: Element.self), accesses: accesses, samplers: samplers) }
        }

        public static func texture(_ texture: (any MTLTexture)?) -> Self { .textures([texture]) }

        var references: (accesses: [PassResourceUsage]?, samplers: [any MTLSamplerState]) {
            switch self {
            case .buffer(_, _, _, let accesses, let samplers), .bytes(_, _, let accesses, let samplers): (accesses, samplers)
            case .intersectionFunctionTable(_, let accesses, let samplers): (accesses, samplers)
            case .accelerationStructure(_, let accesses): (accesses, [])
            default: (nil, [])
            }
        }

        func usages(for access: ResourceAccess) -> [PassResourceUsage] {
            switch self {
            case .textures(let textures): textures.compactMap { $0.map { PassResourceUsage(resource: $0, access: access) } }
            case .buffer(let buffer, let offset, _, _, _): [PassResourceUsage(buffer: buffer, bytes: offset..<buffer.length, access: access)]
            case .tensor(let tensor): [PassResourceUsage(resource: tensor, access: access)]
            case .accelerationStructure(let structure, _): [PassResourceUsage(resource: structure, access: access)]
            case .visibleFunctionTable(let table): [PassResourceUsage(resource: table, access: access)]
            case .intersectionFunctionTable(let table, _, _): [PassResourceUsage(resource: table, access: access)]
            case .sampler, .threadgroupMemory, .bytes: []
            }
        }

        package func declaringAccesses(_ resources: [PassResourceUsage]) -> Self {
            switch self {
            case .buffer(let buffer, let offset, let layout, _, let samplers): .buffer(buffer, offset: offset, layout: layout, accesses: resources, samplers: samplers)
            case .bytes(let bytes, let layout, _, let samplers): .bytes(bytes, layout: layout, accesses: resources, samplers: samplers)
            default: preconditionFailure("Only buffer arguments can declare indirect resources")
            }
        }
    }

    @CaseDescription public enum Binding: Hashable, Sendable {
        case named(String)
        case buffer(Int)
        case texture(Int)
        case sampler(Int)
        case tensor(Int)
        case threadgroupMemory(Int)
        case accelerationStructure(Int)
        case visibleFunctionTable(Int)
        case intersectionFunctionTable(Int)

        init?(_ binding: any MTLBinding) {
            let index = binding.index
            switch binding.type {
            case .buffer: self = .buffer(index)
            case .texture: self = .texture(index)
            case .sampler: self = .sampler(index)
            case .tensor: self = .tensor(index)
            case .threadgroupMemory: self = .threadgroupMemory(index)
            case .primitiveAccelerationStructure, .instanceAccelerationStructure: self = .accelerationStructure(index)
            case .visibleFunctionTable: self = .visibleFunctionTable(index)
            case .intersectionFunctionTable: self = .intersectionFunctionTable(index)
            default: return nil
            }
        }
    }

    public enum Grid: Sendable {
        case threads(MTLSize, threadsPerThreadgroup: MTLSize? = nil)
        case threadgroups(MTLSize, threadsPerThreadgroup: MTLSize? = nil)
        case cooperative(MTLSize, simdgroups: Int)
        case indirect(arguments: any MTLBuffer, offset: Int = 0)
        case indirectThreadgroups(arguments: any MTLBuffer, offset: Int = 0, threadsPerThreadgroup: MTLSize? = nil)
    }

    public enum Draw: Sendable {
        case primitives(MTLPrimitiveType, vertexCount: Int, vertexStart: Int = 0, instances: Int = 1, baseInstance: Int = 0)
        case indexed(MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, instances: Int = 1, baseVertex: Int = 0, baseInstance: Int = 0)
        case indirect(MTLPrimitiveType, arguments: any MTLBuffer, offset: Int = 0)
        case indexedIndirect(MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, arguments: any MTLBuffer, offset: Int = 0)
        case batch([Self])
    }

    public enum MeshGrid: Sendable {
        case threads(MTLSize)
        case threadgroups(MTLSize)
        case indirect(arguments: any MTLBuffer, offset: Int = 0)
    }

    public enum RenderShader: Sendable {
        case request(RenderRequest, library: Library? = nil)
        case compiled(any MTLRenderPipelineState)

        public static func functions(
            vertex: String, fragment: String, library: Library? = nil, constants: [Int: FunctionConstantValue] = [:], vertexConstants: [Int: FunctionConstantValue]? = nil,
            linkage: FunctionLinkage = FunctionLinkage(), blendModes: [PipelineBlendMode] = [], writeMasks: [MTLColorWriteMask] = []
        ) -> Self {
            let attachments = RenderRequest.Attachment.listed(blendModes, writeMasks)
            return .request(
                RenderRequest(.vertex(vertex), fragment: fragment, attachments: attachments, constants: constants, geometryConstants: vertexConstants, linkage: linkage), library: library)
        }

        public static func mesh(
            _ mesh: String, object: String? = nil, fragment: String? = nil, library: Library? = nil, constants: [Int: FunctionConstantValue] = [:], linkage: FunctionLinkage = FunctionLinkage(),
            blendModes: [PipelineBlendMode] = [], writeMasks: [MTLColorWriteMask] = []
        ) -> Self {
            let attachments = RenderRequest.Attachment.listed(blendModes, writeMasks)
            return .request(RenderRequest(.mesh(mesh, object: object), fragment: fragment, attachments: attachments, constants: constants, linkage: linkage), library: library)
        }

        public static func tile(_ function: String, library: Library? = nil, constants: [Int: FunctionConstantValue] = [:]) -> Self {
            .request(RenderRequest(.tile(function), constants: constants), library: library)
        }

        var label: String {
            switch self {
            case .request(let request, _): request.label
            case .compiled(let pipeline): pipeline.label ?? "Compiled draw"
            }
        }
    }

    public struct RenderCommand: Sendable {
        enum Stage: Hashable, Sendable {
            case vertex
            case object
            case mesh
            case fragment
            case tile

            var stages: (hazards: MTLStages, table: MTLRenderStages) {
                switch self {
                case .vertex: (.vertex, .vertex)
                case .object: (.object, .object)
                case .mesh: (.mesh, .mesh)
                case .fragment: (.fragment, .fragment)
                case .tile: (.tile, .tile)
                }
            }

            func bindings(in reflection: MTLRenderPipelineReflection) -> [any MTLBinding] {
                switch self {
                case .vertex: reflection.vertexBindings
                case .object: reflection.objectBindings
                case .mesh: reflection.meshBindings
                case .fragment: reflection.fragmentBindings
                case .tile: reflection.tileBindings
                }
            }
        }

        enum Invocation: Sendable {
            case draw(Draw)
            case mesh(MeshGrid, meshThreads: MTLSize?, objectThreads: MTLSize?)
            case tile(MTLSize?)

            var stages: [Stage] {
                switch self {
                case .draw: [.vertex, .fragment]
                case .mesh: [.object, .mesh, .fragment]
                case .tile: [.tile]
                }
            }
        }

        let shader: RenderShader
        let invocation: Invocation
        let stageArguments: [Stage: [Binding: Argument]]
        var sharedArguments: [Binding: Argument] = [:]
        let state: RenderState
        var allowsSpareArguments = false

        public static func draw(
            _ shader: RenderShader, _ geometry: Draw, vertexBindings: [Binding: Argument] = [:], fragmentBindings: [Binding: Argument] = [:], sharedBindings: [Binding: Argument] = [:],
            state: RenderState = RenderState()
        ) -> Self { Self(shader: shader, invocation: .draw(geometry), stageArguments: [.vertex: vertexBindings, .fragment: fragmentBindings], sharedArguments: sharedBindings, state: state) }

        public static func mesh(
            _ shader: RenderShader, _ grid: MeshGrid, meshThreads: MTLSize? = nil, objectThreads: MTLSize? = nil, objectBindings: [Binding: Argument] = [:], meshBindings: [Binding: Argument] = [:],
            fragmentBindings: [Binding: Argument] = [:], sharedBindings: [Binding: Argument] = [:], state: RenderState = RenderState()
        ) -> Self {
            Self(
                shader: shader, invocation: .mesh(grid, meshThreads: meshThreads, objectThreads: objectThreads),
                stageArguments: [.object: objectBindings, .mesh: meshBindings, .fragment: fragmentBindings], sharedArguments: sharedBindings, state: state)
        }

        public static func tile(_ shader: RenderShader, threads: MTLSize? = nil, bindings: [Binding: Argument] = [:], state: RenderState = RenderState()) -> Self {
            Self(shader: shader, invocation: .tile(threads), stageArguments: [.tile: bindings], state: state)
        }
    }

    final class Render: Sendable {
        let descriptor: Mutex<MTL4RenderPassDescriptor>
        let label: String

        init(descriptor: sending MTL4RenderPassDescriptor, label: String) {
            self.descriptor = Mutex(descriptor)
            self.label = label
        }

        func attachments(on device: any MTLDevice) throws(RenderingError) -> RenderAttachments {
            try descriptor.withLock { descriptor throws(RenderingError) in try RenderAttachments(descriptor, device: device) }
        }
    }

    enum ComputeShader: Sendable {
        case request(ComputeRequest, library: Library?)
        case compiled(any MTLComputePipelineState)
    }

    enum Operation: Sendable {
        case compute(ComputeShader, [Binding: Argument], grid: Grid?)
        case render(Render, [RenderCommand])
        case transfer(Transfer)
        case recorded(label: String, filling: (any MTLTexture)?, record: @Sendable (inout PassGraph) throws(RenderingError) -> Void)
        case model(name: String, arguments: [Binding: Argument], dimensions: [Int: [Int]], library: Library?)
        case plan(Plan)
        case transient(@Sendable (inout TransientPool) throws(RenderingError) -> (memory: any MTLResource, passes: [Pass]))
        case awaited(@Sendable (Renderer, FrameRing) async throws(RenderingError) -> [Pass])
    }

    let operation: Operation
    var allowsSpareArguments = false
    let weight: Double
    let cut: scheduling_axis_flags

    public init(
        _ shader: String, bindings: [Binding: Argument] = [:], library: Library? = nil, constants: [Int: FunctionConstantValue] = [:], linkage: FunctionLinkage = FunctionLinkage(), grid: Grid? = nil,
        cut: scheduling_axis_flags = [], weight: Double = 1
    ) { self.init(ComputeRequest(shader, constants: constants, linkage: linkage), bindings: bindings, library: library, grid: grid, cut: cut, weight: weight) }

    public init(
        _ request: ComputeRequest, bindings: [Binding: Argument] = [:], library: Library? = nil, grid: Grid? = nil, cut: scheduling_axis_flags = [], weight: Double = 1
    ) { self.init(.compute(.request(request, library: library), bindings, grid: grid), cut: cut, weight: weight) }

    public init(pipeline: any MTLComputePipelineState, bindings: [Binding: Argument] = [:], grid: Grid? = nil, cut: scheduling_axis_flags = [], weight: Double = 1) {
        self.init(.compute(.compiled(pipeline), bindings, grid: grid), cut: cut, weight: weight)
    }

    private init(_ operation: Operation, cut: scheduling_axis_flags = [], weight: Double = 1) {
        self.operation = operation
        (self.cut, self.weight) = (cut, weight)
    }

    public static func render(
        into target: any MTLTexture, load: MTLLoadAction = .clear, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), resolvingTo resolve: (any MTLTexture)? = nil, label: String? = nil,
        weight: Double = 1, @ListBuilder<RenderCommand> _ commands: () -> [RenderCommand] = { [] }
    ) -> Self {
        let commands = commands()
        return render(descriptor: .color(target, load: load, clear: clear, resolvingTo: resolve), label: label ?? commands.first?.shader.label ?? "Render", weight: weight, { commands })
    }

    public static func render(
        descriptor: sending MTL4RenderPassDescriptor, label: String, weight: Double = 1, @ListBuilder<RenderCommand> _ commands: () -> [RenderCommand] = { [] }
    ) -> Self { Self(.render(Render(descriptor: descriptor, label: label), commands()), weight: weight) }

    // --- [TRANSFERS]

    public static func copy(from source: any MTLTexture, region: MTLRegion? = nil, to target: any MTLTexture, at origin: MTLOrigin? = nil) -> Self {
        Self(.transfer(.texture(source, region: region, to: target, at: origin)))
    }

    public static func copy(from source: any MTLBuffer, to target: any MTLBuffer, size: Int, sourceOffset: Int = 0, targetOffset: Int = 0) -> Self {
        Self(.transfer(.buffer(source, from: sourceOffset, to: target, at: targetOffset, size: size)))
    }

    public static func copy(from source: TensorSlice, to target: TensorSlice) -> Self { Self(.transfer(.tensor(source, to: target))) }

    public static func fill(_ buffer: any MTLBuffer, range: Range<Int>, value: UInt8) -> Self { Self(.transfer(.fill(buffer, range: range, value: value))) }

    // --- [RECORDINGS]

    public static func recorded(_ label: String, filling target: (any MTLTexture)? = nil, _ record: @escaping @Sendable (inout PassGraph) throws(RenderingError) -> Void) -> Self {
        Self(.recorded(label: label, filling: target, record: record))
    }

    public static func encode(
        label: String, reads: [any MTLAllocation] = [], writes: [any MTLAllocation] = [], stages: MTLStages = [.dispatch, .blit],
        _ body: @escaping @Sendable (inout ComputePassScope) throws(RenderingError) -> Void
    ) -> Self {
        let usages = reads.map { PassResourceUsage(resource: $0, access: .read(stages: stages)) } + writes.map { PassResourceUsage(resource: $0, access: .write(stages: stages)) }
        return .recorded(label) { graph throws(RenderingError) in try graph.computePass(label: label, usages: usages, body) }
    }

    public static func upscale(_ source: any MTLTexture, to target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode = .linear) -> Self {
        .recorded("MetalFX spatial", filling: target) { graph throws(RenderingError) in try graph.encode(scaling: source, to: target, mode: mode) }
    }

    public static func upscale(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) -> Self {
        .recorded("MetalFX temporal", filling: frame.output) { graph throws(RenderingError) in try graph.encode(frame, using: upscaler) }
    }

    public static func denoise(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) -> Self {
        .recorded("MetalFX denoiser", filling: frame.output) { graph throws(RenderingError) in try graph.encode(frame, using: denoiser) }
    }

    public static func interpolate(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) -> Self {
        .recorded("MetalFX interpolation", filling: frame.output) { graph throws(RenderingError) in try graph.encode(frame, using: interpolator) }
    }

    public static func model(_ tensors: [Binding: any MTLTensor], function: String = "main", library: Library? = nil, inputDimensions: [Int: [Int]] = [:]) -> Self {
        Self(.model(name: function, arguments: tensors.mapValues(Argument.tensor), dimensions: inputDimensions, library: library))
    }

    // --- [PROGRAMS]

    public static func plan(_ plan: Plan) -> Self { Self(.plan(plan)) }

    public static func awaiting(_ passes: @escaping @Sendable (Renderer, FrameRing) async throws(RenderingError) -> [Pass]) -> Self { Self(.awaited(passes)) }

    public static func transient(
        _ descriptor: sending MTLTextureDescriptor, label: String? = nil, @ListBuilder<Pass> _ passes: @escaping @Sendable (any MTLTexture) throws(RenderingError) -> [Pass]
    ) -> Self {
        let held = Mutex(descriptor)
        return Self(
            .transient { pool throws(RenderingError) in
                let texture = try held.withLock { descriptor throws(RenderingError) in try pool.texture(descriptor, label: label) }
                return (texture, try passes(texture))
            })
    }

    public static func transient(bytes: Int, label: String? = nil, @ListBuilder<Pass> _ passes: @escaping @Sendable (any MTLBuffer) throws(RenderingError) -> [Pass]) -> Self {
        Self(
            .transient { pool throws(RenderingError) in
                let buffer = try pool.buffer(length: bytes, label: label)
                return (buffer, try passes(buffer))
            })
    }

    static func placing(_ passes: [Self], in pool: inout TransientPool, changing plans: inout PlanChanges, history: FrameHistory) throws(RenderingError) -> [Self] {
        try passes.map { pass throws(RenderingError) -> [Self] in
            switch pass.operation {
            case .plan(let plan): return try pool.passes(of: plan, changing: &plans, history: history).passes
            case .transient(let lend):
                let (memory, passes) = try lend(&pool)
                let placed = try placing(passes, in: &pool, changing: &plans, history: history)
                pool.giveBack(memory)
                return placed
            case .compute, .render, .transfer, .recorded, .model, .awaited: return [pass]
            }
        }.flatMap(\.self)
    }

    // --- [ARGUMENTS]

    public static func bindings(_ textures: [(any MTLTexture)?] = [], buffers: [Argument?] = []) -> [Binding: Argument] {
        let inputs = textures.enumerated().lazy.map { index, texture in (Binding.texture(index), Argument.texture(texture)) }
        let arguments = buffers.enumerated().lazy.compactMap { index, argument in
            argument.map { value in
                let slot: Binding =
                    switch value {
                    case .accelerationStructure: .accelerationStructure(index)
                    case .visibleFunctionTable: .visibleFunctionTable(index)
                    case .intersectionFunctionTable: .intersectionFunctionTable(index)
                    case .tensor: .tensor(index)
                    default: .buffer(index)
                    }
                return (slot, value)
            }
        }
        return Dictionary(uniqueKeysWithValues: chain(inputs, arguments))
    }
}

extension RenderRequest.Attachment {
    fileprivate static func listed(_ blends: [PipelineBlendMode], _ masks: [MTLColorWriteMask]) -> [Self] {
        (0..<max(blends.count, masks.count)).map { index in Self(blend: index < blends.count ? blends[index] : .disabled, writeMask: index < masks.count ? masks[index] : .all) }
    }
}

@resultBuilder public enum ListBuilder<Element>: Sendable {
    public static func buildExpression(_ element: Element) -> [Element] { [element] }
    public static func buildExpression(_ elements: [Element]) -> [Element] { elements }
    public static func buildBlock(_ components: [Element]...) -> [Element] { components.flatMap(\.self) }
    public static func buildOptional(_ component: [Element]?) -> [Element] { component ?? [] }
    public static func buildEither(first: [Element]) -> [Element] { first }
    public static func buildEither(second: [Element]) -> [Element] { second }
    public static func buildArray(_ components: [[Element]]) -> [Element] { components.flatMap(\.self) }
    public static func buildLimitedAvailability(_ component: [Element]) -> [Element] { component }
}
