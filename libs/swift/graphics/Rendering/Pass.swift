internal import Algorithms
internal import Encoding
@unsafe @preconcurrency public import Metal
public import MetalFX
internal import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class FrameHistory: Sendable {
    private struct State {
        var textures: [AnyHashable: any MTLTexture] = [:]
        var revision = revisions.wrappingAdd(1, ordering: .relaxed).newValue
    }

    private static let revisions = Atomic<UInt64>(0)

    let metalFX = MetalFXResources()
    let prepared: PreparedResources
    private let state = Mutex(State())

    init(device: any MTLDevice) { prepared = PreparedResources(device: device) }

    var revision: UInt64 { state.withLock { $0.revision } }

    func texture(_ name: some Hashable & Sendable, like template: any MTLTexture, size: MTLSize, usage: MTLTextureUsage) throws(RenderingError) -> any MTLTexture {
        try state.withLock { state throws(RenderingError) in
            let key = AnyHashable(name)
            switch state.textures[key] {
            case let texture?
            where texture.width == size.width && texture.height == size.height && texture.depth == size.depth && texture.pixelFormat == template.pixelFormat
                && texture.textureType == template.textureType && texture.mipmapLevelCount == template.mipmapLevelCount && texture.arrayLength == template.arrayLength
                && texture.sampleCount == template.sampleCount && texture.usage == usage && texture.device === template.device:
                return texture
            default:
                let texture = try Frame.makeTexture(like: template, size: size, usage: usage)
                state.textures[key] = texture
                return texture
            }
        }
    }

    func removeAll() {
        prepared.cancel()
        state.withLock { $0 = State() }
    }
}

public struct Frame: Sendable {
    public let target: any MTLTexture
    public let time: Double
    private let history: FrameHistory

    init(target: any MTLTexture, time: Double, history: FrameHistory) {
        self.target = target
        self.time = time
        self.history = history
    }

    public var size: MTLSize { Self.size(of: target) }

    public func texture(like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(RenderingError) -> any MTLTexture {
        let template = template ?? target
        return try Self.makeTexture(like: template, size: size ?? Self.size(of: template), usage: usage)
    }

    public func history(
        _ key: some Hashable & Sendable, like template: (any MTLTexture)? = nil, size: MTLSize? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
    ) throws(RenderingError) -> any MTLTexture {
        let template = template ?? target
        return try history.texture(key, like: template, size: size ?? Self.size(of: template), usage: usage)
    }

    private static func size(of texture: any MTLTexture) -> MTLSize { MTLSize(width: texture.width, height: texture.height, depth: texture.depth) }

    static func makeTexture(like template: any MTLTexture, size: MTLSize, usage: MTLTextureUsage) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = template.pixelFormat
        descriptor.textureType = template.textureType
        descriptor.width = size.width
        descriptor.height = size.height
        descriptor.depth = size.depth
        descriptor.mipmapLevelCount = template.mipmapLevelCount
        descriptor.arrayLength = template.arrayLength
        descriptor.sampleCount = template.sampleCount
        descriptor.storageMode = .private
        descriptor.usage = usage
        return try template.device.texture(descriptor)
    }
}

public struct Pass: Sendable {
    public enum Library: Sendable {
        case rendering
        case bundle(ShaderBundle)
        case pipeline(PipelineLibrary)
    }

    public final class Transient: Sendable {
        public let bytes: Int
        public let label: String?

        public init(bytes: Int, label: String? = nil) {
            self.bytes = bytes
            self.label = label
        }
    }

    public enum Argument: Sendable {
        case textures([(any MTLTexture)?])
        case buffer(any MTLBuffer, offset: Int = 0, layout: RecordLayout? = nil, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = [])
        case transient(Transient)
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

        fileprivate var unplaced: Transient? {
            switch self {
            case .transient(let transient): transient
            default: nil
            }
        }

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
            case .sampler, .threadgroupMemory, .bytes, .transient: []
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
        case functions(
            vertex: String, fragment: String, library: Library? = nil, constants: FunctionConstants = [:], vertexConstants: FunctionConstants? = nil, linkage: FunctionLinkage = FunctionLinkage(),
            blendModes: [PipelineBlendMode] = [], writeMasks: [MTLColorWriteMask] = [])
        case mesh(
            String, object: String? = nil, fragment: String? = nil, library: Library? = nil, constants: FunctionConstants = [:], linkage: FunctionLinkage = FunctionLinkage(),
            blendModes: [PipelineBlendMode] = [], writeMasks: [MTLColorWriteMask] = [])
        case compiled(any MTLRenderPipelineState)

        var label: String {
            switch self {
            case .functions(let vertex, let fragment, _, _, _, _, _, _): "\(vertex)+\(fragment)"
            case .mesh(let mesh, _, _, _, _, _, _, _): mesh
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
            case draw(RenderShader, Draw)
            case mesh(RenderShader, MeshGrid, meshThreads: MTLSize?, objectThreads: MTLSize?)
            case tile(String, library: Library?, constants: FunctionConstants, threads: MTLSize?)
        }

        let invocation: Invocation
        let stageArguments: [Stage: [Binding: Argument]]
        let sharedArguments: [Binding: Argument]
        let state: RenderState
        var allowsSpareArguments = false

        var label: String {
            switch invocation {
            case .draw(let shader, _), .mesh(let shader, _, _, _): shader.label
            case .tile(let function, _, _, _): function
            }
        }

        public static func draw(
            _ shader: RenderShader, _ geometry: Draw, vertexBindings: [Binding: Argument] = [:], fragmentBindings: [Binding: Argument] = [:], sharedBindings: [Binding: Argument] = [:],
            state: RenderState = RenderState()
        ) -> Self { Self(invocation: .draw(shader, geometry), stageArguments: [.vertex: vertexBindings, .fragment: fragmentBindings], sharedArguments: sharedBindings, state: state) }

        public static func mesh(
            _ shader: RenderShader, _ grid: MeshGrid, meshThreads: MTLSize? = nil, objectThreads: MTLSize? = nil, objectBindings: [Binding: Argument] = [:], meshBindings: [Binding: Argument] = [:],
            fragmentBindings: [Binding: Argument] = [:], sharedBindings: [Binding: Argument] = [:], state: RenderState = RenderState()
        ) -> Self {
            Self(
                invocation: .mesh(shader, grid, meshThreads: meshThreads, objectThreads: objectThreads), stageArguments: [.object: objectBindings, .mesh: meshBindings, .fragment: fragmentBindings],
                sharedArguments: sharedBindings, state: state)
        }

        public static func tile(
            _ function: String, bindings: [Binding: Argument] = [:], library: Library? = nil, constants: FunctionConstants = [:], threads: MTLSize? = nil, state: RenderState = RenderState()
        ) -> Self { Self(invocation: .tile(function, library: library, constants: constants, threads: threads), stageArguments: [.tile: bindings], sharedArguments: [:], state: state) }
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
        case function(String, FunctionConstants, Library?, FunctionLinkage)
        case compiled(any MTLComputePipelineState)
    }

    enum Operation: Sendable {
        case compute(ComputeShader, [Binding: Argument], grid: Grid?)
        case render(Render, [RenderCommand])
        case copy(source: any MTLTexture, target: any MTLTexture)
        case copyBuffer(source: any MTLBuffer, sourceOffset: Int, target: any MTLBuffer, targetOffset: Int, size: Int)
        case fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8)
        case fillTransient(Transient, value: UInt8)
        case spatial(source: any MTLTexture, target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode)
        case effect(label: String, encode: @Sendable (inout PassGraph) throws(RenderingError) -> Void)
        case model(name: String, arguments: [Binding: Argument], dimensions: [Int: [Int]], library: Library?)
        case plan(Plan)
        case awaited(@Sendable (Renderer, FrameRing) async throws(RenderingError) -> [Pass])
        case native(label: String, usages: [PassResourceUsage], body: @Sendable (inout ComputePassScope) throws(RenderingError) -> Void)
    }

    let operation: Operation
    var allowsSpareArguments = false
    var weight = 1.0
    var cut: scheduling_axis_flags = []

    public init(_ shader: String, bindings: [Binding: Argument] = [:], library: Library? = nil, constants: FunctionConstants = [:], linkage: FunctionLinkage = FunctionLinkage(), grid: Grid? = nil) {
        operation = .compute(.function(shader, constants, library, linkage), bindings, grid: grid)
    }

    public init(pipeline: any MTLComputePipelineState, bindings: [Binding: Argument] = [:], grid: Grid? = nil) { operation = .compute(.compiled(pipeline), bindings, grid: grid) }

    private init(_ operation: Operation) { self.operation = operation }

    public static func render(
        into target: any MTLTexture, load: MTLLoadAction = .clear, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), resolvingTo resolve: (any MTLTexture)? = nil, label: String? = nil,
        @ListBuilder<RenderCommand> _ commands: () -> [RenderCommand] = { [] }
    ) -> Self {
        let commands = commands()
        return render(descriptor: .color(target, load: load, clear: clear, resolvingTo: resolve), label: label ?? commands.first?.label ?? "Render", { commands })
    }

    public static func render(descriptor: sending MTL4RenderPassDescriptor, label: String, @ListBuilder<RenderCommand> _ commands: () -> [RenderCommand] = { [] }) -> Self {
        Self(.render(Render(descriptor: descriptor, label: label), commands()))
    }

    public static func copy(from source: any MTLTexture, to target: any MTLTexture) -> Self { Self(.copy(source: source, target: target)) }

    public static func copy(from source: any MTLBuffer, to target: any MTLBuffer, size: Int, sourceOffset: Int = 0, targetOffset: Int = 0) -> Self {
        Self(.copyBuffer(source: source, sourceOffset: sourceOffset, target: target, targetOffset: targetOffset, size: size))
    }

    public static func fill(_ buffer: any MTLBuffer, range: Range<Int>, value: UInt8) -> Self { Self(.fill(buffer: buffer, range: range, value: value)) }

    public static func fill(_ transient: Transient, value: UInt8) -> Self { Self(.fillTransient(transient, value: value)) }

    public static func upscale(_ source: any MTLTexture, to target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode = .linear) -> Self {
        Self(.spatial(source: source, target: target, mode: mode))
    }

    public static func upscale(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) -> Self {
        Self(.effect(label: "MetalFX temporal") { graph throws(RenderingError) in try graph.encode(frame, using: upscaler) })
    }

    public static func denoise(_ frame: TemporalDenoiser.Frame, using denoiser: TemporalDenoiser) -> Self {
        Self(.effect(label: "MetalFX denoiser") { graph throws(RenderingError) in try graph.encode(frame, using: denoiser) })
    }

    public static func interpolate(_ frame: FrameInterpolator.Frame, using interpolator: FrameInterpolator) -> Self {
        Self(.effect(label: "MetalFX interpolation") { graph throws(RenderingError) in try graph.encode(frame, using: interpolator) })
    }

    public static func model(_ tensors: [Binding: any MTLTensor], function: String = "main", library: Library? = nil, inputDimensions: [Int: [Int]] = [:]) -> Self {
        Self(.model(name: function, arguments: tensors.mapValues(Argument.tensor), dimensions: inputDimensions, library: library))
    }

    public static func plan(_ plan: Plan) -> Self { Self(.plan(plan)) }

    public static func awaiting(_ passes: @escaping @Sendable (Renderer, FrameRing) async throws(RenderingError) -> [Pass]) -> Self { Self(.awaited(passes)) }

    public static func encode(
        label: String, reads: [any MTLAllocation] = [], writes: [any MTLAllocation] = [], stages: MTLStages = [.dispatch, .blit],
        _ body: @escaping @Sendable (inout ComputePassScope) throws(RenderingError) -> Void
    ) -> Self {
        let usages = reads.map { PassResourceUsage(resource: $0, access: .read(stages: stages)) } + writes.map { PassResourceUsage(resource: $0, access: .write(stages: stages)) }
        return Self(.native(label: label, usages: usages, body: body))
    }

    // --- [TRANSIENTS]

    private var transients: [Transient] {
        switch operation {
        case .compute(_, let arguments, _): arguments.values.compactMap(\.unplaced)
        case .render(_, let commands): commands.flatMap { command in chain(command.stageArguments.values.flatMap(\.values), command.sharedArguments.values).compactMap(\.unplaced) }
        case .fillTransient(let transient, _): [transient]
        default: []
        }
    }

    var follows: Bool {
        switch operation {
        case .plan(let plan): plan.stream != nil
        default: false
        }
    }

    static func placing(_ passes: [Self], in pool: inout TransientPool, changing plans: inout PlanChanges, history: FrameHistory) throws(RenderingError) -> [Self] {
        let shared = passes.flatMap(\.transients).uniqued(on: ObjectIdentifier.init)
        let buffers = Dictionary(uniqueKeysWithValues: try shared.map { transient throws(RenderingError) in (ObjectIdentifier(transient), try pool.buffer(for: transient)) })
        return try passes.map { pass throws(RenderingError) in
            switch pass.operation {
            case .plan(let plan): try pool.passes(of: plan, changing: &plans, history: history).passes
            default: [buffers.isEmpty ? pass : pass.placed(in: buffers)]
            }
        }.flatMap(\.self)
    }

    private func placed(in buffers: [ObjectIdentifier: any MTLBuffer]) -> Self {
        func bound(_ arguments: [Binding: Argument]) -> [Binding: Argument] {
            arguments.mapValues { argument in argument.unplaced.flatMap { buffers[ObjectIdentifier($0)] }.map { buffer in Argument.buffer(buffer) } ?? argument }
        }
        return switch operation {
        case .compute(let shader, let arguments, let grid): Self(.compute(shader, bound(arguments), grid: grid))
        case .render(let render, let commands):
            Self(
                .render(
                    render,
                    commands.map { command in
                        RenderCommand(invocation: command.invocation, stageArguments: command.stageArguments.mapValues(bound), sharedArguments: bound(command.sharedArguments), state: command.state)
                    }))
        case .fillTransient(let transient, let value): buffers[ObjectIdentifier(transient)].map { buffer in Self(.fill(buffer: buffer, range: 0..<transient.bytes, value: value)) } ?? self
        default: self
        }
    }

    package static func bindings(_ textures: [(any MTLTexture)?] = [], buffers: [Argument?] = []) -> [Binding: Argument] {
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
