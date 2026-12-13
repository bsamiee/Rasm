public import Foundation
@unsafe @preconcurrency public import Metal
public import MetalFX
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

final class FrameHistory: Sendable {
    private struct State {
        var textures: [String: any MTLTexture] = [:]
        var revision: UInt64 = 0
    }

    let metalFX = MetalFXResources()
    private let state = Mutex(State())

    var revision: UInt64 { state.withLock { $0.revision } }

    func texture(_ key: String, like template: any MTLTexture, usage: MTLTextureUsage) throws(RenderingError) -> any MTLTexture {
        try state.withLock { state throws(RenderingError) in
            switch state.textures[key] {
            case let texture?
            where texture.width == template.width && texture.height == template.height && texture.depth == template.depth && texture.pixelFormat == template.pixelFormat
                && texture.textureType == template.textureType && texture.mipmapLevelCount == template.mipmapLevelCount && texture.arrayLength == template.arrayLength
                && texture.sampleCount == template.sampleCount && texture.usage == usage && texture.device === template.device:
                return texture
            default:
                let texture = try Frame.makeTexture(like: template, usage: usage)
                state.textures[key] = texture
                return texture
            }
        }
    }

    func removeAll() {
        state.withLock { state in
            state.textures.removeAll()
            state.revision &+= 1
        }
    }
}

public struct Frame: Sendable {
    public let target: any MTLTexture
    public let time: Double
    private let history: FrameHistory

    public var size: MTLSize { MTLSize(width: target.width, height: target.height, depth: target.depth) }

    init(target: any MTLTexture, time: Double, history: FrameHistory) {
        self.target = target
        self.time = time
        self.history = history
    }

    public func texture(like template: (any MTLTexture)? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(RenderingError) -> any MTLTexture {
        try Self.makeTexture(like: template ?? target, usage: usage)
    }

    public func history(_ key: String, like template: (any MTLTexture)? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(RenderingError) -> any MTLTexture {
        try history.texture(key, like: template ?? target, usage: usage)
    }

    static func makeTexture(like template: any MTLTexture, usage: MTLTextureUsage) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor()
        descriptor.pixelFormat = template.pixelFormat
        descriptor.textureType = template.textureType
        descriptor.width = template.width
        descriptor.height = template.height
        descriptor.depth = template.depth
        descriptor.mipmapLevelCount = template.mipmapLevelCount
        descriptor.arrayLength = template.arrayLength
        descriptor.sampleCount = template.sampleCount
        descriptor.storageMode = .private
        descriptor.usage = usage
        return switch template.device.makeTexture(descriptor: descriptor) {
        case let texture?: texture
        case nil: throw .init(.unavailable(.texture(width: template.width, height: template.height)))
        }
    }
}

public struct Pass: Sendable {
    public enum Library: Sendable {
        case rendering
        case bundle(Bundle)
        case pipeline(PipelineLibrary)
    }

    public enum Argument: Sendable {
        case texture(any MTLTexture)
        case textures([(any MTLTexture)?])
        case buffer(any MTLBuffer, offset: Int = 0, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = [])
        case sampler(any MTLSamplerState)
        case tensor(any MTLTensor)
        case accelerationStructure(any MTLAccelerationStructure, accesses: [PassResourceUsage]? = nil)
        case visibleFunctionTable(any MTLVisibleFunctionTable)
        case intersectionFunctionTable(any MTLIntersectionFunctionTable, accesses: [PassResourceUsage], samplers: [any MTLSamplerState] = [])
        case threadgroupMemory(Int)
        case bytes([UInt8], accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = [])

        public static func value(_ value: borrowing some BitwiseCopyable, accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = []) -> Self {
            withUnsafeBytes(of: value) { bytes in unsafe .bytes(Array(bytes), accesses: accesses, samplers: samplers) }
        }

        public static func array<Element: BitwiseCopyable>(_ values: [Element], accesses: [PassResourceUsage]? = nil, samplers: [any MTLSamplerState] = []) -> Self {
            values.withUnsafeBytes { bytes in unsafe .bytes(Array(bytes), accesses: accesses, samplers: samplers) }
        }

        public static func optionalTexture(_ texture: (any MTLTexture)?) -> Self { .textures([texture]) }

        fileprivate var allocations: [any MTLAllocation] {
            switch self {
            case .texture(let texture): [texture]
            case .textures(let textures): textures.compactMap(\.self)
            case .buffer(let buffer, _, _, _): [buffer]
            case .tensor(let tensor): [tensor]
            case .accelerationStructure(let structure, _): [structure]
            case .visibleFunctionTable(let table): [table]
            case .intersectionFunctionTable(let table, _, _): [table]
            case .sampler, .threadgroupMemory, .bytes: []
            }
        }

        fileprivate var references: (accesses: [PassResourceUsage]?, samplers: [any MTLSamplerState]) {
            switch self {
            case .buffer(_, _, let accesses, let samplers), .bytes(_, let accesses, let samplers): (accesses, samplers)
            case .intersectionFunctionTable(_, let accesses, let samplers): (accesses, samplers)
            case .accelerationStructure(_, let accesses): (accesses, [])
            default: (nil, [])
            }
        }

        fileprivate var textureValues: [(any MTLTexture)?]? {
            switch self {
            case .texture(let texture): [texture]
            case .textures(let textures): textures
            default: nil
            }
        }

        func declaringAccesses(_ resources: [PassResourceUsage]) -> Self {
            switch self {
            case .buffer(let buffer, let offset, _, let samplers): .buffer(buffer, offset: offset, accesses: resources, samplers: samplers)
            case .bytes(let bytes, _, let samplers): .bytes(bytes, accesses: resources, samplers: samplers)
            default: preconditionFailure("Only buffer arguments can declare indirect resources")
            }
        }
    }

    public enum Binding: Hashable, Sendable {
        case buffer(Int)
        case texture(Int)
        case sampler(Int)
        case tensor(Int)
        case threadgroupMemory(Int)
        case accelerationStructure(Int)
        case visibleFunctionTable(Int)
        case intersectionFunctionTable(Int)

        fileprivate init?(_ binding: any MTLBinding) {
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
        case threadgroups(MTLSize, threadsPerThreadgroup: MTLSize)
        case indirect(arguments: any MTLBuffer, offset: Int = 0)
    }

    public enum Draw: Sendable {
        case primitives(MTLPrimitiveType, vertexCount: Int, vertexStart: Int = 0, instances: Int = 1, baseInstance: Int = 0)
        case indexed(MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, instances: Int = 1, baseVertex: Int = 0, baseInstance: Int = 0)
        case indirect(MTLPrimitiveType, arguments: any MTLBuffer, offset: Int = 0)
        case indexedIndirect(MTLPrimitiveType, indexType: MTLIndexType, indexBuffer: any MTLBuffer, indices: Range<Int>, arguments: any MTLBuffer, offset: Int = 0)
    }

    public enum MeshGrid: Sendable {
        case threads(MTLSize)
        case threadgroups(MTLSize)
        case indirect(arguments: any MTLBuffer, offset: Int = 0)
    }

    public enum RenderShader: Sendable {
        case functions(
            vertex: String, fragment: String, library: Library? = nil, constants: FunctionConstants = [:], vertexConstants: FunctionConstants? = nil, blendModes: [PipelineBlendMode] = [],
            writeMasks: [MTLColorWriteMask] = [])
        case compiled(any MTLRenderPipelineState)
    }

    public struct RenderCommand: Sendable {
        enum Stage: Hashable, Sendable {
            case vertex
            case object
            case mesh
            case fragment

            var stages: (hazards: MTLStages, table: MTLRenderStages) {
                switch self {
                case .vertex: (.vertex, .vertex)
                case .object: (.object, .object)
                case .mesh: (.mesh, .mesh)
                case .fragment: (.fragment, .fragment)
                }
            }

            func bindings(in reflection: MTLRenderPipelineReflection) -> [any MTLBinding] {
                switch self {
                case .vertex: reflection.vertexBindings
                case .object: reflection.objectBindings
                case .mesh: reflection.meshBindings
                case .fragment: reflection.fragmentBindings
                }
            }
        }

        enum StageArguments: Sendable {
            case named([String: Argument])
            case indexed([Binding: Argument])
        }

        enum Invocation: Sendable {
            case draw(RenderShader, Draw)
            case mesh(any MTLRenderPipelineState, MeshGrid, meshThreads: MTLSize, objectThreads: MTLSize?)
        }

        let invocation: Invocation
        let stageArguments: [Stage: StageArguments]
        let sharedArguments: [String: Argument]
        let depthStencil: (any MTLDepthStencilState)?

        public static func draw(
            _ shader: RenderShader, _ geometry: Draw, vertexArguments: [String: Argument] = [:], fragmentArguments: [String: Argument] = [:], depthStencil: (any MTLDepthStencilState)? = nil
        ) -> Self {
            Self(invocation: .draw(shader, geometry), stageArguments: [.vertex: .named(vertexArguments), .fragment: .named(fragmentArguments)], sharedArguments: [:], depthStencil: depthStencil)
        }

        public static func draw(
            _ shader: RenderShader, _ geometry: Draw, vertexBindings: [Binding: Argument] = [:], fragmentBindings: [Binding: Argument] = [:], depthStencil: (any MTLDepthStencilState)? = nil
        ) -> Self {
            Self(invocation: .draw(shader, geometry), stageArguments: [.vertex: .indexed(vertexBindings), .fragment: .indexed(fragmentBindings)], sharedArguments: [:], depthStencil: depthStencil)
        }

        public static func mesh(
            _ pipeline: any MTLRenderPipelineState, _ grid: MeshGrid, meshThreads: MTLSize, objectThreads: MTLSize? = nil, objectArguments: [String: Argument] = [:],
            meshArguments: [String: Argument] = [:], fragmentArguments: [String: Argument] = [:], depthStencil: (any MTLDepthStencilState)? = nil
        ) -> Self {
            Self(
                invocation: .mesh(pipeline, grid, meshThreads: meshThreads, objectThreads: objectThreads),
                stageArguments: [.object: .named(objectArguments), .mesh: .named(meshArguments), .fragment: .named(fragmentArguments)], sharedArguments: [:], depthStencil: depthStencil)
        }
    }

    final class Render: Sendable {
        let descriptor: Mutex<MTL4RenderPassDescriptor>
        let label: String

        init(descriptor: sending MTL4RenderPassDescriptor, label: String) {
            self.descriptor = Mutex(descriptor)
            self.label = label
        }

        static func color(
            _ target: any MTLTexture, load: MTLLoadAction, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), resolvingTo resolve: (any MTLTexture)? = nil
        ) -> sending MTL4RenderPassDescriptor {
            let descriptor = MTL4RenderPassDescriptor()
            descriptor.colorAttachments[0]?.texture = target
            descriptor.colorAttachments[0]?.resolveTexture = resolve
            descriptor.colorAttachments[0]?.loadAction = load
            descriptor.colorAttachments[0]?.storeAction = resolve == nil ? .store : .multisampleResolve
            descriptor.colorAttachments[0]?.clearColor = clear
            return descriptor
        }
    }

    enum ComputeShader: Sendable {
        case function(String, FunctionConstants, Library?)
        case compiled(any MTLComputePipelineState)
    }

    enum ComputeArguments: Sendable {
        case named([String: Argument])
        case indexed([Binding: Argument])
    }

    enum Operation: Sendable {
        case compute(ComputeShader, ComputeArguments, grid: Grid?)
        case render(Render, [RenderCommand])
        case copy(source: any MTLTexture, target: any MTLTexture)
        case copyBuffer(source: any MTLBuffer, sourceOffset: Int, target: any MTLBuffer, targetOffset: Int, size: Int)
        case fill(buffer: any MTLBuffer, range: Range<Int>, value: UInt8)
        case spatial(source: any MTLTexture, target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode)
        case temporal(TemporalUpscaler.Frame, TemporalUpscaler)
        case model(name: String, arguments: [String: Argument], dimensions: [Int: [Int]], library: Library?)
        case vector(VectorSceneData, target: any MTLTexture)
        case native(label: String, usages: [PassResourceUsage], body: @Sendable (inout ComputePassScope) throws(RenderingError) -> Void)
    }

    let operation: Operation

    public init(_ shader: String, _ arguments: [String: Argument] = [:], library: Library? = nil, constants: FunctionConstants = [:], grid: Grid? = nil) {
        operation = .compute(.function(shader, constants, library), .named(arguments), grid: grid)
    }

    public init(_ shader: String, bindings: [Binding: Argument], library: Library? = nil, constants: FunctionConstants = [:], grid: Grid? = nil) {
        operation = .compute(.function(shader, constants, library), .indexed(bindings), grid: grid)
    }

    public init(pipeline: any MTLComputePipelineState, _ arguments: [String: Argument] = [:], grid: Grid? = nil) { operation = .compute(.compiled(pipeline), .named(arguments), grid: grid) }

    public init(pipeline: any MTLComputePipelineState, bindings: [Binding: Argument], grid: Grid? = nil) { operation = .compute(.compiled(pipeline), .indexed(bindings), grid: grid) }

    public init(
        vertex: String, fragment: String, into target: any MTLTexture, vertexCount: Int, resolvingTo resolveTarget: (any MTLTexture)? = nil, primitive: MTLPrimitiveType = .triangle,
        instances: Int = 1, blend: PipelineBlendMode = .disabled, load: MTLLoadAction = .clear, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), library: Library? = nil,
        constants: FunctionConstants = [:], vertexArguments: [String: Argument] = [:], fragmentArguments: [String: Argument] = [:], _ arguments: [String: Argument] = [:]
    ) {
        let command = RenderCommand(
            invocation: .draw(
                .functions(vertex: vertex, fragment: fragment, library: library, constants: constants, blendModes: [blend]), .primitives(primitive, vertexCount: vertexCount, instances: instances)),
            stageArguments: [.vertex: .named(vertexArguments), .fragment: .named(fragmentArguments)], sharedArguments: arguments, depthStencil: nil)
        self = .render(descriptor: Render.color(target, load: load, clear: clear, resolvingTo: resolveTarget), label: "\(vertex)+\(fragment)", [command])
    }

    private init(_ operation: Operation) { self.operation = operation }

    public static func render(descriptor: sending MTL4RenderPassDescriptor, label: String, _ commands: [RenderCommand]) -> Self {
        Self(.render(Render(descriptor: descriptor, label: label), commands))
    }

    public static func mesh(
        _ pipeline: any MTLRenderPipelineState, into target: any MTLTexture, threadgroups: MTLSize, meshThreads: MTLSize, objectThreads: MTLSize? = nil, load: MTLLoadAction = .clear,
        objectArguments: [String: Argument] = [:], meshArguments: [String: Argument] = [:], fragmentArguments: [String: Argument] = [:], _ arguments: [String: Argument] = [:]
    ) -> Self {
        let command = RenderCommand(
            invocation: .mesh(pipeline, .threadgroups(threadgroups), meshThreads: meshThreads, objectThreads: objectThreads),
            stageArguments: [.object: .named(objectArguments), .mesh: .named(meshArguments), .fragment: .named(fragmentArguments)], sharedArguments: arguments, depthStencil: nil)
        return .render(descriptor: Render.color(target, load: load), label: pipeline.label ?? "Mesh draw", [command])
    }

    public static func copy(from source: any MTLTexture, to target: any MTLTexture) -> Self { Self(.copy(source: source, target: target)) }

    public static func copy(from source: any MTLBuffer, sourceOffset: Int = 0, to target: any MTLBuffer, targetOffset: Int = 0, size: Int) -> Self {
        Self(.copyBuffer(source: source, sourceOffset: sourceOffset, target: target, targetOffset: targetOffset, size: size))
    }

    public static func fill(_ buffer: any MTLBuffer, range: Range<Int>, value: UInt8) -> Self { Self(.fill(buffer: buffer, range: range, value: value)) }

    public static func upscale(_ source: any MTLTexture, to target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode = .linear) -> Self {
        Self(.spatial(source: source, target: target, mode: mode))
    }

    public static func upscale(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) -> Self { Self(.temporal(frame, upscaler)) }

    public static func model(_ tensors: [String: any MTLTensor], function: String = "main", library: Library? = nil, inputDimensions: [Int: [Int]] = [:]) -> Self {
        Self(.model(name: function, arguments: tensors.mapValues(Argument.tensor), dimensions: inputDimensions, library: library))
    }

    public static func vector(_ scene: VectorSceneData, into target: any MTLTexture) -> Self { Self(.vector(scene, target: target)) }

    public static func encode(
        label: String, reads: [any MTLAllocation] = [], writes: [any MTLAllocation] = [], stages: MTLStages = [.dispatch, .blit], _ body: @escaping @Sendable (inout ComputePassScope) throws(RenderingError) -> Void
    ) -> Self {
        let usages = reads.map { PassResourceUsage(resource: $0, access: .read(stages: stages)) } + writes.map { PassResourceUsage(resource: $0, access: .write(stages: stages)) }
        return Self(.native(label: label, usages: usages, body: body))
    }
}

@resultBuilder public enum PassBuilder: Sendable {
    public static func buildExpression(_ pass: Pass) -> [Pass] { [pass] }
    public static func buildExpression(_ passes: [Pass]) -> [Pass] { passes }
    public static func buildBlock(_ components: [Pass]...) -> [Pass] { components.flatMap(\.self) }
    public static func buildOptional(_ component: [Pass]?) -> [Pass] { component ?? [] }
    public static func buildEither(first: [Pass]) -> [Pass] { first }
    public static func buildEither(second: [Pass]) -> [Pass] { second }
    public static func buildArray(_ components: [[Pass]]) -> [Pass] { components.flatMap(\.self) }
    public static func buildLimitedAvailability(_ component: [Pass]) -> [Pass] { component }
}

// --- [SERVICES] ------------------------------------------------------------------------

struct ReflectedArguments: Sendable {
    struct Binding: Sendable {
        let value: Pass.Argument
        let index: Int
        let alignment: Int
        let usages: [PassResourceUsage]
    }

    private struct IndirectReferences: OptionSet, Sendable {
        let rawValue: UInt8
        static let allocations = Self(rawValue: 1 << 0)
        static let samplers = Self(rawValue: 1 << 1)
        static let unreflected = Self(rawValue: 1 << 2)
    }

    let buffers: Int
    let textures: Int
    let samplers: Int
    let bindings: [Binding]

    var usages: [PassResourceUsage] { bindings.flatMap(\.usages) }

    var threadgroupMemory: [(index: Int, length: Int)] {
        bindings.compactMap { binding in
            switch binding.value {
            case .threadgroupMemory(let length): (binding.index, length)
            default: nil
            }
        }
    }

    init(
        _ reflection: [any MTLBinding], arguments: [String: Pass.Argument], stages: MTLStages, device: any MTLDevice, overriding overrides: [String: Pass.Argument]? = nil
    ) throws(RenderingError) {
        switch overrides {
        case let overrides?: try Self.validateNames(overrides, reflected: reflection)
        case nil: ()
        }
        let active = reflection.filter { binding in
            switch binding.type {
            case .imageblockData, .imageblock, .objectPayload: false
            case .tensor: true
            default: binding.isUsed
            }
        }
        buffers =
            (active.lazy.filter { binding in
                switch binding.type {
                case .buffer, .tensor, .primitiveAccelerationStructure, .instanceAccelerationStructure, .visibleFunctionTable, .intersectionFunctionTable: true
                default: false
                }
            }.map(\.index).max() ?? -1) + 1
        textures = active.lazy.filter { $0.type == .texture }.map { $0.index + Self.textureCount($0 as? any MTLTextureBinding) }.max() ?? 0
        samplers = (active.lazy.filter { binding in binding.type == .sampler }.map(\.index).max() ?? -1) + 1
        bindings = try active.map { binding throws(RenderingError) in
            switch overrides?[binding.name] ?? arguments[binding.name] {
            case let argument?: try Self.bind(argument, to: binding, stages: stages, device: device)
            case nil: throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
            }
        }
    }

    static func validateNames(_ arguments: [String: Pass.Argument], reflected: [any MTLBinding]) throws(RenderingError) {
        let names = Set(reflected.map(\.name))
        let unknown = arguments.keys.filter { !names.contains($0) }.sorted()
        try RenderingError.require(unknown.isEmpty, .argumentNames(unknown))
    }

    static func named(_ arguments: [Pass.Binding: Pass.Argument], reflected: [any MTLBinding]) throws(RenderingError) -> [String: Pass.Argument] {
        let bindings = reflected.compactMap { binding in Pass.Binding(binding).map { ($0, binding.name) } }
        let names = Dictionary(bindings, uniquingKeysWith: { first, _ in first })
        return Dictionary(
            try arguments.map { slot, argument throws(RenderingError) in
                switch names[slot] {
                case let name?: (name, argument)
                case nil: throw .init(.unmet(.argument(slot)))
                }
            }, uniquingKeysWith: { first, _ in first })
    }

    func makeTable(in graph: inout PassGraph) throws(RenderingError) -> (any MTL4ArgumentTable)? {
        switch (buffers, textures, samplers) {
        case (0, 0, 0): return nil
        default:
            let scratchSlices: [(index: Int, binding: BufferBinding)] = try bindings.compactMap { binding throws(RenderingError) in
                switch binding.value {
                case .bytes(let bytes, _, _): (binding.index, try graph.scratch.allocate(bytes.span, alignment: binding.alignment).binding)
                default: nil
                }
            }
            var bufferValues = [BufferBinding](repeating: .address(0), count: buffers)
            var textureValues = [(any MTLTexture)?](repeating: nil, count: textures)
            var samplerValues = [(any MTLSamplerState)?](repeating: nil, count: samplers)
            scratchSlices.forEach { index, binding in bufferValues[index] = binding }
            bindings.forEach { binding in
                let index = binding.index
                switch binding.value {
                case .buffer(let buffer, let offset, _, _): bufferValues[index] = .buffer(buffer, offset: offset)
                case .tensor(let tensor): bufferValues[index] = .resource(tensor.gpuResourceID)
                case .accelerationStructure(let structure, _): bufferValues[index] = .resource(structure.gpuResourceID)
                case .visibleFunctionTable(let table): bufferValues[index] = .resource(table.gpuResourceID)
                case .intersectionFunctionTable(let table, _, _): bufferValues[index] = .resource(table.gpuResourceID)
                case .bytes: ()
                case .texture(let texture): textureValues[index] = texture
                case .textures(let textures): textureValues.replaceSubrange(index..<(index + textures.count), with: textures)
                case .sampler(let sampler): samplerValues[index] = sampler
                case .threadgroupMemory: ()
                }
                binding.value.references.samplers.forEach { graph.residency.retain(sampler: $0) }
            }
            return try graph.argumentTable(buffers: bufferValues, textures: textureValues, samplers: samplerValues)
        }
    }

    private static func bind(_ argument: Pass.Argument, to binding: any MTLBinding, stages: MTLStages, device: any MTLDevice) throws(RenderingError) -> Binding {
        let bufferBinding = binding as? any MTLBufferBinding
        let alignment = max(bufferBinding?.bufferAlignment ?? 1, 1)
        let requiredBytes = bufferBinding?.bufferDataSize ?? 0
        let valid: Bool =
            switch (binding.type, argument) {
            case (.texture, _):
                switch (binding as? any MTLTextureBinding, argument.textureValues) {
                case (let reflection?, let textures?) where textures.count == Self.textureCount(reflection):
                    textures.allSatisfy { texture in
                        texture.map { $0.textureType == reflection.textureType && $0.device === device && Self.canBind($0, for: Self.textureUsage(binding.access)) } ?? true
                    }
                default: false
                }
            case (.buffer, .buffer(let buffer, let offset, _, _)):
                buffer.device === device && requiredBytes <= buffer.length && 0..<buffer.length ~= offset && offset <= buffer.length - requiredBytes
                    && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment))
            case (.buffer, .bytes(let bytes, _, _)): binding.access == .readOnly && requiredBytes > 0 && bytes.count >= requiredBytes
            case (.sampler, .sampler(let sampler)): sampler.device === device
            case (.tensor, .tensor(let tensor)): tensor.device === device && Self.matches(tensor, binding: binding as? any MTLTensorBinding, stages: stages)
            case (.primitiveAccelerationStructure, .accelerationStructure(let structure, _)), (.instanceAccelerationStructure, .accelerationStructure(let structure, _)): structure.device === device
            case (.visibleFunctionTable, .visibleFunctionTable(let table)): table.device === device
            case (.intersectionFunctionTable, .intersectionFunctionTable(let table, _, _)): table.device === device
            case (.threadgroupMemory, .threadgroupMemory(let length)):
                (stages == .dispatch || stages == .object) && length >= max((binding as? any MTLThreadgroupBinding)?.threadgroupMemoryDataSize ?? 0, 1) && length <= device.maxThreadgroupMemoryLength
            default: false
            }
        try RenderingError.require(valid, .binding(name: binding.name, index: binding.index))
        let references = argument.references
        let inlineBytes: [UInt8]? =
            switch argument {
            case .bytes(let bytes, _, _): bytes
            default: nil
            }
        let layout = binding.type == .buffer ? Self.references(in: bufferBinding, bytes: inlineBytes) : []
        switch layout {
        case _ where layout.contains(.allocations) && references.accesses?.isEmpty != false:
            throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where layout.contains(.samplers) && references.samplers.isEmpty:
            throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where layout.contains(.unreflected) && references.accesses == nil && references.samplers.isEmpty:
            throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where binding.type == .instanceAccelerationStructure && references.accesses == nil:
            throw .init(.unmet(.binding(name: binding.name, index: binding.index)))
        case _ where references.samplers.contains(where: { $0.device !== device }):
            throw .init(.unmet(.sameDevice))
        default: ()
        }
        let access: ResourceAccess =
            switch binding.access {
            case .readOnly: .read(stages: stages)
            case .writeOnly: .write(stages: stages)
            case .readWrite: .readWrite(stages: stages)
            @unknown default: .readWrite(stages: stages)
            }
        let direct = argument.allocations.map { PassResourceUsage(resource: $0, access: access) }
        let referenced = try (references.accesses ?? []).map { entry throws(RenderingError) in
            let resource = entry.resource
            switch resource.owningDevice {
            case let owner? where owner === device:
                let narrowed: ResourceAccess =
                    switch entry.access {
                    case .read: .read(stages: stages)
                    case .write: .write(stages: stages)
                    case .readWrite: .readWrite(stages: stages)
                    }
                let textureUsage: MTLTextureUsage = [narrowed.readStages.isEmpty ? [] : .shaderRead, narrowed.writeStages.isEmpty ? [] : .shaderWrite]
                switch resource as? any MTLTexture {
                case let texture? where !Self.canBind(texture, for: textureUsage):
                    throw .init(.unmet(.textureUsage(textureUsage)))
                default: ()
                }
                return PassResourceUsage(resource: resource, access: narrowed)
            default: throw .init(.unmet(.sameDevice))
            }
        }
        let value: Pass.Argument =
            switch (argument, stages) {
            case (.threadgroupMemory(let length), .dispatch): .threadgroupMemory(((length - 1) / 16 + 1) * 16)
            default: argument
            }
        return Binding(value: value, index: binding.index, alignment: alignment, usages: direct + referenced)
    }

    private static func textureCount(_ binding: (any MTLTextureBinding)?) -> Int { max(binding?.arrayLength ?? 0, 1) }

    private static func canBind(_ texture: any MTLTexture, for usage: MTLTextureUsage) -> Bool {
        !texture.isFramebufferOnly && texture.storageMode != .memoryless && (texture.usage == .unknown || texture.usage.isSuperset(of: usage))
    }

    private static func textureUsage(_ access: MTLBindingAccess) -> MTLTextureUsage {
        switch access {
        case .readOnly: .shaderRead
        case .writeOnly: .shaderWrite
        case .readWrite: [.shaderRead, .shaderWrite]
        @unknown default: [.shaderRead, .shaderWrite]
        }
    }

    private static func matches(_ tensor: any MTLTensor, binding: (any MTLTensorBinding)?, stages: MTLStages) -> Bool {
        switch binding {
        case let binding? where binding.tensorDataType == tensor.dataType:
            let usage: MTLTensorUsage =
                switch stages {
                case .machineLearning: .machineLearning
                case .dispatch: .compute
                default: .render
                }
            let dimensionsMatch =
                binding.dimensions.map { expected in
                    let given = tensor.dimensions
                    return expected.rank == given.rank && zip(expected.extents, given.extents).allSatisfy { required, actual in required == -1 || required == actual }
                } ?? true
            let planes = tensor.auxiliaryPlanes
            let planesMatch =
                planes.count == binding.auxiliaryPlanes.count
                && binding.auxiliaryPlanes.allSatisfy { expected in
                    planes.contains { given in given.planeType == expected.planeType && given.dataType == expected.dataType && given.blockFactors.extents == expected.blockFactors.extents }
                }
            return tensor.usage.contains(usage) && dimensionsMatch && planesMatch
        default: return false
        }
    }

    private static func references(in binding: (any MTLBufferBinding)?, bytes: [UInt8]?) -> IndirectReferences {
        switch binding {
        case let binding?:
            let pointer = binding.bufferPointerType
            let type = binding.bufferDataType == .none ? pointer?.elementType ?? .none : binding.bufferDataType
            let reflected = references(in: type, structure: { binding.bufferStructType ?? pointer?.elementStructType() }, array: { pointer?.elementArrayType() }, bytes: bytes, offset: 0)
            return pointer?.elementIsArgumentBuffer == true && reflected.isEmpty && type != .struct && type != .array ? .unreflected : reflected
        case nil: return .unreflected
        }
    }

    private static func references(in type: MTLDataType, structure: () -> MTLStructType?, array: () -> MTLArrayType?, bytes: [UInt8]?, offset: Int) -> IndirectReferences {
        switch type {
        case .struct:
            structure().map { layout in
                layout.members.reduce(IndirectReferences()) { references, member in
                    references.union(Self.references(in: member.dataType, structure: member.structType, array: member.arrayType, bytes: bytes, offset: offset + member.offset))
                }
            } ?? .unreflected
        case .array:
            array().map { layout in
                let count = bytes == nil ? min(layout.arrayLength, 1) : layout.arrayLength
                return (0..<count).reduce(IndirectReferences()) { references, index in
                    references.union(Self.references(in: layout.elementType, structure: layout.elementStructType, array: layout.element, bytes: bytes, offset: offset + index * layout.stride))
                }
            } ?? .unreflected
        case .sampler: isNullReference(bytes, offset: offset, width: MemoryLayout<MTLResourceID>.size) ? [] : .samplers
        case .pointer: isNullReference(bytes, offset: offset, width: MemoryLayout<MTLGPUAddress>.size) ? [] : .allocations
        case .texture, .visibleFunctionTable, .intersectionFunctionTable, .primitiveAccelerationStructure, .instanceAccelerationStructure, .tensor, .indirectCommandBuffer, .renderPipeline,
            .computePipeline:
            isNullReference(bytes, offset: offset, width: MemoryLayout<MTLResourceID>.size) ? [] : .allocations
        case .none: .unreflected
        default: []
        }
    }

    private static func isNullReference(_ bytes: [UInt8]?, offset: Int, width: Int) -> Bool {
        switch bytes {
        case let bytes? where offset >= 0 && offset <= bytes.count - width: bytes[offset..<(offset + width)].allSatisfy { $0 == 0 }
        default: false
        }
    }
}
