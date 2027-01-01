internal import Algorithms
internal import Encoding
@unsafe @preconcurrency public import Metal
public import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public struct Pass: Sendable {
    public enum Library: Sendable {
        case rendering
        case bundle(ShaderBundle, dependencies: [ShaderBundle] = [])
        case pipeline(PipelineLibrary)

        init(_ bundle: ShaderBundle?) { self = bundle.map { bundle in .bundle(bundle) } ?? .rendering }

        var injected: PipelineLibrary? {
            switch self {
            case .pipeline(let library): library
            case .rendering, .bundle: nil
            }
        }

        var bundles: [ShaderBundle] {
            switch self {
            case .bundle(let first, let dependencies): Array(chain([first], chain(dependencies, [.rendering])).uniqued())
            case .rendering, .pipeline: [.rendering]
            }
        }
    }

    public enum Argument: Sendable {
        case textures([(any MTLTexture)?])
        case buffer(
            any MTLBuffer, offset: Int = 0, length: Int? = nil, layout: RecordLayout? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = [], attributeStride: Int? = nil)
        case sampler(any MTLSamplerState)
        case tensor(any MTLTensor)
        case accelerationStructure(any MTLAccelerationStructure, accesses: [PassResourceUsage]? = nil)
        case visibleFunctionTable(any MTLVisibleFunctionTable)
        case intersectionFunctionTable(any MTLIntersectionFunctionTable, accesses: [PassResourceUsage], samplers: [any MTLSamplerState] = [])
        case threadgroupMemory(Int, offset: Int? = nil)
        case bytes([UInt8], layout: RecordLayout? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = [])

        var references: (accesses: [PassResourceUsage]?, samplers: [any MTLSamplerState]) {
            switch self {
            case .buffer(_, _, _, _, let accesses, let samplers, _), .bytes(_, _, let accesses, let samplers): (accesses, samplers)
            case .intersectionFunctionTable(_, let accesses, let samplers): (accesses, samplers)
            case .accelerationStructure(_, let accesses): (accesses, [])
            default: (nil, [])
            }
        }

        public static func value<Value: BitwiseCopyable>(_ value: Value, storage: RecordStorage<Value>? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = []) -> Self {
            .array(Span(ofOne: value), storage: storage, accesses: accesses, samplers: samplers)
        }

        public static func array<Element: BitwiseCopyable>(
            _ values: [Element], storage: RecordStorage<Element>? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = []
        ) -> Self { .array(values.span, storage: storage, accesses: accesses, samplers: samplers) }

        public static func array<Element: BitwiseCopyable>(
            _ values: Span<Element>, storage: RecordStorage<Element>? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = []
        ) -> Self {
            let layout = storage?.layout ?? RecordLayout(of: Element.self)
            return .bytes(layout.bytes(copying: values), layout: layout, accesses: accesses, samplers: samplers)
        }

        public static func texture(_ texture: (any MTLTexture)?) -> Self { .textures([texture]) }

        func usages(for access: ResourceAccess) throws(RenderingError) -> [PassResourceUsage] {
            func usage(_ resource: any MTLAllocation) -> PassResourceUsage { PassResourceUsage(resource: resource, access: access) }
            switch self {
            case .textures(let textures): return textures.compactMap { $0.map(usage) }
            case .buffer(let buffer, let offset, let length, _, _, _, _): return [try PassResourceUsage(buffer: buffer, bytes: buffer.region(offset: offset, length: length), access: access)]
            case .tensor(let tensor): return [usage(tensor)]
            case .accelerationStructure(let structure, _): return [usage(structure)]
            case .visibleFunctionTable(let table): return [usage(table)]
            case .intersectionFunctionTable(let table, _, _): return [usage(table)]
            case .sampler, .threadgroupMemory, .bytes: return []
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

        public init?(_ binding: any MTLBinding) {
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

        var label: String {
            switch self {
            case .request(let request, _): request.label
            case .compiled(let pipeline): pipeline.label ?? "Compiled draw"
            }
        }

        public static func functions(
            vertex: String, fragment: String? = nil, library: Library? = nil, constants: [Int: FunctionConstantValue] = [:], vertexConstants: [Int: FunctionConstantValue]? = nil,
            linkage: FunctionLinkage = FunctionLinkage(), vertexLinkage: FunctionLinkage? = nil, blendModes: [PipelineBlendMode] = [], writeMasks: [MTLColorWriteMask] = []
        ) -> Self {
            let request = RenderRequest(
                .vertex(vertex), fragment: fragment, attachments: RenderRequest.Attachment.listed(blendModes, writeMasks), constants: constants, geometryConstants: vertexConstants, linkage: linkage,
                geometryLinkage: vertexLinkage)
            return .request(request, library: library)
        }

        public static func mesh(
            _ mesh: String, object: String? = nil, fragment: String? = nil, library: Library? = nil, constants: [Int: FunctionConstantValue] = [:],
            geometryConstants: [Int: FunctionConstantValue]? = nil, linkage: FunctionLinkage = FunctionLinkage(), meshLinkage: FunctionLinkage? = nil, objectLinkage: FunctionLinkage? = nil,
            blendModes: [PipelineBlendMode] = [], writeMasks: [MTLColorWriteMask] = []
        ) -> Self {
            let request = RenderRequest(
                .mesh(mesh, object: object), fragment: fragment, attachments: RenderRequest.Attachment.listed(blendModes, writeMasks), constants: constants, geometryConstants: geometryConstants,
                linkage: linkage, geometryLinkage: meshLinkage, objectLinkage: objectLinkage)
            return .request(request, library: library)
        }

        public static func tile(_ function: String, library: Library? = nil, constants: [Int: FunctionConstantValue] = [:], linkage: FunctionLinkage = FunctionLinkage()) -> Self {
            .request(RenderRequest(.tile(function), constants: constants, linkage: linkage), library: library)
        }
    }

    public struct RenderCommand: Sendable {
        struct Stage: Sendable {
            static let vertex = Self(hazards: .vertex, table: .vertex, bindings: \.vertexBindings)
            static let object = Self(hazards: .object, table: .object, bindings: \.objectBindings)
            static let mesh = Self(hazards: .mesh, table: .mesh, bindings: \.meshBindings)
            static let fragment = Self(hazards: .fragment, table: .fragment, bindings: \.fragmentBindings)
            static let tile = Self(hazards: .tile, table: .tile, bindings: \.tileBindings)

            let hazards: MTLStages
            let table: MTLRenderStages
            let bindings: @Sendable (MTLRenderPipelineReflection) -> [any MTLBinding]
        }

        enum Invocation: Sendable {
            case draw(Draw)
            case mesh(MeshGrid, meshThreads: MTLSize?, objectThreads: MTLSize?)
            case tile(MTLSize?)
        }

        let shader: RenderShader
        let invocation: Invocation
        let stageArguments: [(stage: Stage, arguments: [Binding: Argument])]
        var sharedArguments: [Binding: Argument] = [:]
        let state: RenderState
        var planned: Planned?

        public static func draw(
            _ shader: RenderShader, _ geometry: Draw, vertexBindings: [Binding: Argument] = [:], fragmentBindings: [Binding: Argument] = [:], sharedBindings: [Binding: Argument] = [:],
            state: RenderState = RenderState()
        ) -> Self { Self(shader: shader, invocation: .draw(geometry), stageArguments: [(.vertex, vertexBindings), (.fragment, fragmentBindings)], sharedArguments: sharedBindings, state: state) }

        public static func mesh(
            _ shader: RenderShader, _ grid: MeshGrid, meshThreads: MTLSize? = nil, objectThreads: MTLSize? = nil, objectBindings: [Binding: Argument] = [:], meshBindings: [Binding: Argument] = [:],
            fragmentBindings: [Binding: Argument] = [:], sharedBindings: [Binding: Argument] = [:], state: RenderState = RenderState()
        ) -> Self {
            Self(
                shader: shader, invocation: .mesh(grid, meshThreads: meshThreads, objectThreads: objectThreads),
                stageArguments: [(.object, objectBindings), (.mesh, meshBindings), (.fragment, fragmentBindings)], sharedArguments: sharedBindings, state: state)
        }

        public static func tile(_ shader: RenderShader, threads: MTLSize? = nil, bindings: [Binding: Argument] = [:], state: RenderState = RenderState()) -> Self {
            Self(shader: shader, invocation: .tile(threads), stageArguments: [(.tile, bindings)], state: state)
        }
    }

    final class Render: Sendable {
        private let descriptor: Mutex<MTL4RenderPassDescriptor>
        let label: String

        init(descriptor: sending MTL4RenderPassDescriptor, label: String) {
            self.descriptor = Mutex(descriptor)
            self.label = label
        }

        func snapshot() throws(RenderingError) -> sending MTL4RenderPassDescriptor {
            let copy = descriptor.withLock { template in template.copy() as? MTL4RenderPassDescriptor }
            return try RenderingError.require(copy, or: .unavailable(.renderEncoder))
        }
    }

    enum ComputeShader: Sendable {
        case request(ComputeRequest, library: Library?)
        case compiled(any MTLComputePipelineState)
    }

    struct Planned: Sendable {
        let reaching: [any MTLResource]
        let upperBound: MTLSize?
    }

    enum Operation: Sendable {
        case compute(ComputeShader, [Binding: Argument], grid: Grid?)
        case render(Render, [RenderCommand])
        case transfer(Transfer)
        case recorded(label: String, filling: (any MTLTexture)?, record: @Sendable (inout PassGraph) throws(RenderingError) -> Void)
        case model(ModelRequest, tensors: [Binding: any MTLTensor], library: Library?)
        case plan(Plan)
        case prepared(PreparedPass)
        case transient(@Sendable (inout TransientPool) throws(RenderingError) -> (memory: any MTLResource, passes: Result<[Pass], RenderingError>))
        case awaited(@Sendable (Renderer, FrameRing) async throws(RenderingError) -> [Pass])
    }

    let operation: Operation
    var planned: Planned?
    let weight: Double
    let cut: scheduling_axis_flags

    public init(
        _ shader: String, bindings: [Binding: Argument] = [:], library: Library? = nil, constants: [Int: FunctionConstantValue] = [:], linkage: FunctionLinkage = FunctionLinkage(), grid: Grid? = nil,
        cut: scheduling_axis_flags = [], weight: Double = 1
    ) { self.init(ComputeRequest(shader, constants: constants, linkage: linkage), bindings: bindings, library: library, grid: grid, cut: cut, weight: weight) }

    public init(_ request: ComputeRequest, bindings: [Binding: Argument] = [:], library: Library? = nil, grid: Grid? = nil, cut: scheduling_axis_flags = [], weight: Double = 1) {
        self.init(.compute(.request(request, library: library), bindings, grid: grid), cut: cut, weight: weight)
    }

    public init(pipeline: any MTLComputePipelineState, bindings: [Binding: Argument] = [:], grid: Grid? = nil, cut: scheduling_axis_flags = [], weight: Double = 1) {
        self.init(.compute(.compiled(pipeline), bindings, grid: grid), cut: cut, weight: weight)
    }

    init(_ prepared: PreparedPass) { self.init(.prepared(prepared)) }

    init(_ operation: Operation, cut: scheduling_axis_flags = [], weight: Double = 1) { (self.operation, self.cut, self.weight) = (operation, cut, weight) }

    // --- [RENDERING] -------------------------------------------------------------------

    public static func render(
        into target: any MTLTexture, load: MTLLoadAction = .clear, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), resolvingTo resolve: (any MTLTexture)? = nil, label: String? = nil,
        weight: Double = 1, @ListBuilder<RenderCommand> _ commands: () -> [RenderCommand] = { [] }
    ) -> Self {
        let commands = commands()
        let render = Render(descriptor: .color(target, load: load, clear: clear, resolvingTo: resolve), label: label ?? commands.first?.shader.label ?? String(describing: Render.self))
        return Self(.render(render, commands), weight: weight)
    }

    public static func render(descriptor: sending MTL4RenderPassDescriptor, label: String, weight: Double = 1, @ListBuilder<RenderCommand> _ commands: () -> [RenderCommand] = { [] }) -> Self {
        Self(.render(Render(descriptor: descriptor, label: label), commands()), weight: weight)
    }

    // --- [TRANSFERS] -------------------------------------------------------------------

    public static func copy(
        from source: any MTLTexture, region: MTLRegion? = nil, sourceLevel: Int = 0, sourceSlice: Int = 0, to target: any MTLTexture, at origin: MTLOrigin? = nil, destinationLevel: Int = 0,
        destinationSlice: Int = 0
    ) -> Self {
        Self(.transfer(.init(copying: source, region: region, level: sourceLevel, slice: sourceSlice, to: target, at: origin, destinationLevel: destinationLevel, destinationSlice: destinationSlice)))
    }

    public static func copy(
        from source: any MTLBuffer, offset: Int = 0, bytesPerRow: Int, bytesPerImage: Int = 0, to target: any MTLTexture, region: MTLRegion, level: Int = 0, slice: Int = 0, options: MTLBlitOption = []
    ) -> Self {
        let rows = Transfer.Rows(buffer: source, offset: offset, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage, options: options)
        return Self(.transfer(.upload(rows, to: .init(texture: target, level: level, slice: slice, origin: region.origin), size: region.size)))
    }

    public static func copy(
        from source: any MTLTexture, region: MTLRegion, level: Int = 0, slice: Int = 0, to target: any MTLBuffer, offset: Int = 0, bytesPerRow: Int, bytesPerImage: Int = 0, options: MTLBlitOption = []
    ) -> Self {
        let rows = Transfer.Rows(buffer: target, offset: offset, bytesPerRow: bytesPerRow, bytesPerImage: bytesPerImage, options: options)
        return Self(.transfer(.read(.init(texture: source, level: level, slice: slice, origin: region.origin), to: rows, size: region.size)))
    }

    public static func copy(from source: any MTLBuffer, to target: any MTLBuffer, size: Int, sourceOffset: Int = 0, targetOffset: Int = 0) -> Self {
        Self(.transfer(.buffer(source, from: sourceOffset, to: target, at: targetOffset, size: size)))
    }

    public static func copy(from source: TensorSlice, to target: TensorSlice) -> Self { Self(.transfer(.tensor(source, to: target))) }
    public static func fill(_ buffer: any MTLBuffer, range: Range<Int>, value: UInt8) -> Self { Self(.transfer(.fill(buffer, range: range, value: value))) }

    // --- [RECORDINGS] ------------------------------------------------------------------

    public static func recorded(_ label: String, filling target: (any MTLTexture)? = nil, _ record: @escaping @Sendable (inout PassGraph) throws(RenderingError) -> Void) -> Self {
        Self(.recorded(label: label, filling: target, record: record))
    }

    public static func encode(
        label: String, reads: [any MTLAllocation] = [], writes: [any MTLAllocation] = [], stages: MTLStages = [.dispatch, .blit],
        _ body: @escaping @Sendable (inout ComputePassScope) throws(RenderingError) -> Void
    ) -> Self {
        let usages: [PassResourceUsage] =
            reads.map { resource in PassResourceUsage(resource: resource, access: .read(stages: stages)) }
            + writes.map { resource in PassResourceUsage(resource: resource, access: .write(stages: stages)) }
        return encode(label: label, usages: usages, body)
    }

    public static func encode(label: String, usages: [PassResourceUsage], _ body: @escaping @Sendable (inout ComputePassScope) throws(RenderingError) -> Void) -> Self {
        .recorded(label) { graph throws(RenderingError) in try graph.computePass(label: label, usages: usages, body) }
    }

    public static func model(_ tensors: [Binding: any MTLTensor], function: String = ModelRequest().function, library: Library? = nil, inputDimensions: [Int: [Int]] = [:]) -> Self {
        Self(.model(ModelRequest(function, inputDimensions: inputDimensions), tensors: tensors, library: library))
    }

    // --- [PROGRAMS] --------------------------------------------------------------------

    public static func plan(_ plan: Plan) -> Self { Self(.plan(plan)) }
    public static func awaiting(@ListBuilder<Pass> _ passes: @escaping @Sendable (Renderer, FrameRing) async throws(RenderingError) -> [Pass]) -> Self { Self(.awaited(passes)) }

    public static func transient(
        _ descriptor: sending MTLTextureDescriptor, label: String? = nil, @ListBuilder<Pass> _ passes: @escaping @Sendable (any MTLTexture) throws(RenderingError) -> [Pass]
    ) -> Self {
        let key = TextureKey(descriptor)
        return Self(
            .transient { pool throws(RenderingError) in
                let texture = try pool.texture(key, label: label)
                return (texture, Result { () throws(RenderingError) in try passes(texture) })
            })
    }

    public static func transient(bytes: Int, label: String? = nil, @ListBuilder<Pass> _ passes: @escaping @Sendable (any MTLBuffer) throws(RenderingError) -> [Pass]) -> Self {
        transient(of: UInt8.self, count: bytes, label: label, passes)
    }

    public static func transient<Element: SendableMetatype>(
        of type: Element.Type, count: Int, label: String? = nil, @ListBuilder<Pass> _ passes: @escaping @Sendable (any MTLBuffer) throws(RenderingError) -> [Pass]
    ) -> Self {
        Self(
            .transient { pool throws(RenderingError) in
                let length = try pool.device.bufferLength(of: type, count: count)
                let buffer = try pool.buffer(length: length, label: label)
                return (buffer, Result { () throws(RenderingError) in try passes(buffer) })
            })
    }

    var requiresPlacement: Bool {
        switch operation {
        case .transient, .plan: true
        default: false
        }
    }

    var isAsynchronous: Bool {
        switch operation {
        case .awaited, .model, .transient: true
        case .compute, .render, .transfer, .recorded, .plan, .prepared: false
        }
    }

    static func expanding(_ passes: [Self], in pool: inout TransientPool, resolving lower: (Plan, inout TransientPool) throws(RenderingError) -> [Self]) throws(RenderingError) -> [Self] {
        func expand(_ pass: Self) throws(RenderingError) -> [Self] {
            switch pass.operation {
            case .plan(let plan): return try lower(plan, &pool)
            case .transient(let lend):
                let (memory, children) = try lend(&pool)
                let expanded = Result { () throws(RenderingError) in try expanding(children.get(), in: &pool, resolving: lower) }
                switch expanded {
                case .success(let children) where children.contains(where: \.isAsynchronous): return children
                default:
                    pool.giveBack(memory)
                    return try expanded.get()
                }
            default: return [pass]
            }
        }
        return try passes.contains(where: \.requiresPlacement) ? passes.map(expand).flatMap(\.self) : passes
    }

    static func placing(_ passes: [Self], in pool: inout TransientPool, changing plans: inout PlanChanges, history: FrameHistory, library: Library) throws(RenderingError) -> [Self] {
        try expanding(passes, in: &pool) { plan, pool throws(RenderingError) in try pool.passes(of: plan, changing: &plans, history: history, library: library).passes }
    }

    // --- [ARGUMENTS] -------------------------------------------------------------------

    public static func bindings(_ textures: [(any MTLTexture)?] = [], buffers: [Argument?] = []) -> [Binding: Argument] {
        let inputs = textures.enumerated().lazy.map { index, texture in (Binding.texture(index), Argument.texture(texture)) }
        let arguments = buffers.enumerated().lazy.compactMap { index, argument in
            argument.map { value in
                let slot: Binding =
                    switch value {
                    case .textures where index >= textures.count: .texture(index)
                    case .sampler: .sampler(index)
                    case .threadgroupMemory: .threadgroupMemory(index)
                    case .accelerationStructure: .accelerationStructure(index)
                    case .visibleFunctionTable: .visibleFunctionTable(index)
                    case .intersectionFunctionTable: .intersectionFunctionTable(index)
                    case .tensor: .tensor(index)
                    case .buffer, .bytes, .textures: .buffer(index)
                    }
                return (slot, value)
            }
        }
        return Dictionary(uniqueKeysWithValues: chain(inputs, arguments))
    }
}

@resultBuilder public enum ListBuilder<Element>: Sendable {
    public static func buildExpression(_ element: Element) -> [Element] { [element] }
    public static func buildExpression(_ elements: [Element]) -> [Element] { elements }
    public static func buildExpression(_ elements: some Sequence<Element>) -> [Element] { Array(elements) }
    public static func buildBlock(_ components: [Element]...) -> [Element] { buildArray(components) }
    public static func buildOptional(_ component: [Element]?) -> [Element] { component ?? [] }
    public static func buildEither(first: [Element]) -> [Element] { first }
    public static func buildEither(second: [Element]) -> [Element] { second }
    public static func buildArray(_ components: [[Element]]) -> [Element] { components.count == 1 ? components[0] : components.flatMap(\.self) }
    public static func buildLimitedAvailability(_ component: [Element]) -> [Element] { component }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RenderRequest.Attachment {
    fileprivate static func listed(_ blends: [PipelineBlendMode], _ masks: [MTLColorWriteMask]) -> [Self] {
        (0..<max(blends.count, masks.count)).map { index in Self(blend: index < blends.count ? blends[index] : .disabled, writeMask: index < masks.count ? masks[index] : .all) }
    }
}
