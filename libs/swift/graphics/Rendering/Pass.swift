public import Encoding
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

    func texture(_ key: String, like template: any MTLTexture, usage: MTLTextureUsage) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        try state.withLock { state throws(DomainError<MetalPipelineReason>) in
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

    public func texture(like template: (any MTLTexture)? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        try Self.makeTexture(like: template ?? target, usage: usage)
    }

    public func history(
        _ key: String, like template: (any MTLTexture)? = nil, usage: MTLTextureUsage = [.shaderRead, .shaderWrite, .renderTarget]
    ) throws(DomainError<MetalPipelineReason>) -> any MTLTexture { try history.texture(key, like: template ?? target, usage: usage) }

    static func makeTexture(like template: any MTLTexture, usage: MTLTextureUsage) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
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
        case nil: throw .init(subject: "Frame", reason: .resourceCreationFailed("MTLTexture"))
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
        case buffer(any MTLBuffer, offset: Int = 0, accesses: [PassResourceUsage]? = nil)
        case sampler(any MTLSamplerState)
        case tensor(any MTLTensor)
        case accelerationStructure(any MTLAccelerationStructure)
        case threadgroupMemory(Int)
        case bytes([UInt8], accesses: [PassResourceUsage]? = nil)

        public static func value(_ value: borrowing some BitwiseCopyable) -> Self { withUnsafeBytes(of: value) { bytes in unsafe .bytes(Array(bytes)) } }

        var allocation: (any MTLAllocation)? {
            switch self {
            case .texture(let texture): texture
            case .buffer(let buffer, _, _): buffer
            case .tensor(let tensor): tensor
            case .accelerationStructure(let structure): structure
            case .sampler, .threadgroupMemory, .bytes: nil
            }
        }

        var indirectAccesses: [PassResourceUsage]? {
            switch self {
            case .buffer(_, _, let accesses), .bytes(_, let accesses): accesses
            default: nil
            }
        }

        func declaringAccesses(_ resources: [PassResourceUsage]) -> Self {
            switch self {
            case .buffer(let buffer, let offset, _): .buffer(buffer, offset: offset, accesses: resources)
            case .bytes(let bytes, _): .bytes(bytes, accesses: resources)
            default: preconditionFailure("Only buffer arguments can declare indirect resources")
            }
        }
    }

    public enum Binding: Hashable, Sendable {
        case buffer(Int), texture(Int), sampler(Int), tensor(Int), threadgroupMemory(Int), accelerationStructure(Int)

        fileprivate init?(_ binding: any MTLBinding) {
            let index = binding.index
            switch binding.type {
            case .buffer: self = .buffer(index)
            case .texture: self = .texture(index)
            case .sampler: self = .sampler(index)
            case .tensor: self = .tensor(index)
            case .threadgroupMemory: self = .threadgroupMemory(index)
            case .primitiveAccelerationStructure, .instanceAccelerationStructure: self = .accelerationStructure(index)
            default: return nil
            }
        }
    }

    public enum Grid: Sendable {
        case threads(MTLSize, threadsPerThreadgroup: MTLSize? = nil)
        case threadgroups(MTLSize, threadsPerThreadgroup: MTLSize)
    }

    struct Draw: Sendable {
        let vertex: String
        let fragment: String
        let target: any MTLTexture
        let resolveTarget: (any MTLTexture)?
        let primitive: MTLPrimitiveType
        let vertexCount: Int
        let instances: Int
        let blend: PipelineBlendMode
        let load: MTLLoadAction
        let clear: MTLClearColor
        let constants: FunctionConstants
        let arguments: [String: Argument]
        let vertexArguments: [String: Argument]
        let fragmentArguments: [String: Argument]
        let library: Library?
    }

    struct Mesh: Sendable {
        let pipeline: any MTLRenderPipelineState
        let target: any MTLTexture
        let groups: MTLSize
        let objectThreads: MTLSize
        let meshThreads: MTLSize
        let load: MTLLoadAction
        let arguments: [String: Argument]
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
        case draw(Draw)
        case mesh(Mesh)
        case copy(source: any MTLTexture, target: any MTLTexture)
        case spatial(source: any MTLTexture, target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode)
        case temporal(TemporalUpscaler.Frame, TemporalUpscaler)
        case model(name: String, arguments: [String: Argument], dimensions: [Int: [Int]], library: Library?)
        case vector(VectorSceneData, target: any MTLTexture)
        case native(label: String, usages: [PassResourceUsage], body: @Sendable (inout ComputePassScope) throws -> Void)
    }

    let operation: Operation

    public init(_ shader: String, _ arguments: [String: Argument] = [:], library: Library? = nil, constants: FunctionConstants = [:], grid: Grid? = nil) {
        operation = .compute(.function(shader, constants, library), .named(arguments), grid: grid)
    }

    public init(_ shader: String, bindings: [Binding: Argument], library: Library? = nil, constants: FunctionConstants = [:], grid: Grid? = nil) {
        operation = .compute(.function(shader, constants, library), .indexed(bindings), grid: grid)
    }

    public init(pipeline: any MTLComputePipelineState, bindings: [Binding: Argument], grid: Grid) { operation = .compute(.compiled(pipeline), .indexed(bindings), grid: grid) }

    public init(
        vertex: String, fragment: String, into target: any MTLTexture, vertexCount: Int, resolvingTo resolveTarget: (any MTLTexture)? = nil, primitive: MTLPrimitiveType = .triangle,
        instances: Int = 1, blend: PipelineBlendMode = .disabled, load: MTLLoadAction = .clear, clear: MTLClearColor = MTLClearColorMake(0, 0, 0, 0), library: Library? = nil,
        constants: FunctionConstants = [:], vertexArguments: [String: Argument] = [:], fragmentArguments: [String: Argument] = [:], _ arguments: [String: Argument] = [:]
    ) {
        operation = .draw(
            Draw(
                vertex: vertex, fragment: fragment, target: target, resolveTarget: resolveTarget, primitive: primitive, vertexCount: vertexCount, instances: instances, blend: blend, load: load,
                clear: clear, constants: constants, arguments: arguments, vertexArguments: vertexArguments, fragmentArguments: fragmentArguments, library: library))
    }

    private init(_ operation: Operation) { self.operation = operation }

    public static func mesh(
        _ pipeline: any MTLRenderPipelineState, into target: any MTLTexture, threadgroups: MTLSize, meshThreads: MTLSize, objectThreads: MTLSize = MTLSize(width: 1, height: 1, depth: 1),
        load: MTLLoadAction = .clear, _ arguments: [String: Argument] = [:]
    ) -> Self { Self(.mesh(Mesh(pipeline: pipeline, target: target, groups: threadgroups, objectThreads: objectThreads, meshThreads: meshThreads, load: load, arguments: arguments))) }

    public static func copy(from source: any MTLTexture, to target: any MTLTexture) -> Self { Self(.copy(source: source, target: target)) }

    public static func upscale(_ source: any MTLTexture, to target: any MTLTexture, mode: MTLFXSpatialScalerColorProcessingMode = .linear) -> Self {
        Self(.spatial(source: source, target: target, mode: mode))
    }

    public static func upscale(_ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler) -> Self { Self(.temporal(frame, upscaler)) }

    public static func model(_ tensors: [String: any MTLTensor], function: String = "main", library: Library? = nil, inputDimensions: [Int: [Int]] = [:]) -> Self {
        Self(.model(name: function, arguments: tensors.mapValues(Argument.tensor), dimensions: inputDimensions, library: library))
    }

    public static func vector(_ scene: VectorSceneData, into target: any MTLTexture) -> Self { Self(.vector(scene, target: target)) }

    public static func encode(
        label: String, reads: [any MTLAllocation] = [], writes: [any MTLAllocation] = [], stages: MTLStages = [.dispatch, .blit], _ body: @escaping @Sendable (inout ComputePassScope) throws -> Void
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

    init(_ reflection: [any MTLBinding], arguments: [String: Pass.Argument], stages: MTLStages, label: String, device: any MTLDevice) throws(DomainError<MetalPipelineReason>) {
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
                case .buffer, .tensor, .primitiveAccelerationStructure, .instanceAccelerationStructure: true
                default: false
                }
            }.map(\.index).max() ?? -1) + 1
        textures = (active.lazy.filter { binding in binding.type == .texture }.map(\.index).max() ?? -1) + 1
        samplers = (active.lazy.filter { binding in binding.type == .sampler }.map(\.index).max() ?? -1) + 1
        bindings = try active.map { binding throws(DomainError<MetalPipelineReason>) in
            switch arguments[binding.name] {
            case let argument?: try Self.bind(argument, to: binding, stages: stages, label: label, device: device)
            case nil: throw .init(subject: label, reason: .invalidPassUsage("Missing argument '\(binding.name)'"))
            }
        }
    }

    static func validateNames(_ arguments: [String: Pass.Argument], reflected: [any MTLBinding], label: String) throws(DomainError<MetalPipelineReason>) {
        let names = Set(reflected.map(\.name))
        let unknown = arguments.keys.filter { !names.contains($0) }.sorted()
        switch unknown.isEmpty {
        case true: ()
        case false: throw .init(subject: label, reason: .invalidPassUsage("Unknown arguments: \(unknown.joined(separator: ", "))"))
        }
    }

    static func named(_ arguments: [Pass.Binding: Pass.Argument], reflected: [any MTLBinding], label: String) throws(DomainError<MetalPipelineReason>) -> [String: Pass.Argument] {
        let bindings = reflected.compactMap { binding in Pass.Binding(binding).map { ($0, binding.name) } }
        let names = Dictionary(bindings, uniquingKeysWith: { first, _ in first })
        return Dictionary(
            try arguments.map { slot, argument throws(DomainError<MetalPipelineReason>) in
                switch names[slot] {
                case let name?: (name, argument)
                case nil: throw .init(subject: label, reason: .invalidPassUsage("No shader argument at \(slot)"))
                }
            }, uniquingKeysWith: { first, _ in first })
    }

    func makeTable(in graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> (any MTL4ArgumentTable)? {
        guard buffers != 0 || textures != 0 || samplers != 0 else { return nil }
        var bufferValues = [BufferBinding](repeating: .address(0), count: buffers)
        var textureValues = [(any MTLTexture)?](repeating: nil, count: textures)
        var samplerValues = [(any MTLSamplerState)?](repeating: nil, count: samplers)
        for binding in bindings {
            let index = binding.index
            switch binding.value {
            case .buffer(let buffer, let offset, _): bufferValues[index] = .buffer(buffer, offset: offset)
            case .tensor(let tensor): bufferValues[index] = .resource(tensor.gpuResourceID)
            case .accelerationStructure(let structure): bufferValues[index] = .resource(structure.gpuResourceID)
            case .bytes(let bytes, _): bufferValues[index] = try graph.scratch.allocate(bytes.span, alignment: binding.alignment).binding
            case .texture(let texture): textureValues[index] = texture
            case .sampler(let sampler): samplerValues[index] = sampler
            case .threadgroupMemory: ()
            }
        }
        return try graph.argumentTable(buffers: bufferValues, textures: textureValues, samplers: samplerValues)
    }

    private static func bind(_ argument: Pass.Argument, to binding: any MTLBinding, stages: MTLStages, label: String, device: any MTLDevice) throws(DomainError<MetalPipelineReason>) -> Binding {
        let bufferBinding = binding as? any MTLBufferBinding
        let alignment = max(bufferBinding?.bufferAlignment ?? 1, 1)
        let requiredBytes = bufferBinding?.bufferDataSize ?? 0
        let valid: Bool =
            switch (binding.type, argument) {
            case (.texture, .texture(let texture)):
                texture.device === device && !texture.isFramebufferOnly && (binding as? any MTLTextureBinding)?.textureType == texture.textureType
                    && (texture.usage == .unknown || texture.usage.isSuperset(of: Self.textureUsage(binding.access)))
            case (.buffer, .buffer(let buffer, let offset, _)):
                buffer.device === device && requiredBytes <= buffer.length && 0..<buffer.length ~= offset && offset <= buffer.length - requiredBytes
                    && (buffer.gpuAddress + UInt64(offset)).isMultiple(of: UInt64(alignment))
            case (.buffer, .bytes(let bytes, _)): binding.access == .readOnly && requiredBytes > 0 && bytes.count == requiredBytes
            case (.sampler, .sampler(let sampler)): sampler.device === device
            case (.tensor, .tensor(let tensor)): tensor.device === device && Self.matches(tensor, binding: binding as? any MTLTensorBinding, stages: stages)
            case (.primitiveAccelerationStructure, .accelerationStructure(let structure)), (.instanceAccelerationStructure, .accelerationStructure(let structure)): structure.device === device
            case (.threadgroupMemory, .threadgroupMemory(let length)):
                length >= max((binding as? any MTLThreadgroupBinding)?.threadgroupMemoryDataSize ?? 0, 1) && length <= device.maxThreadgroupMemoryLength
            default: false
            }
        let indirect = argument.indirectAccesses
        let _: Void =
            switch (valid, indirect == nil && Self.hasIndirectResources(bufferBinding)) {
            case (false, _): throw .init(subject: label, reason: .invalidPassUsage("Incompatible argument '\(binding.name)' at binding \(binding.index)"))
            case (true, true): throw .init(subject: label, reason: .invalidPassUsage("Argument '\(binding.name)' requires buffer-layout reflection or explicitly declared indirect accesses."))
            case (true, false): ()
            }
        let access: ResourceAccess =
            switch binding.access {
            case .readOnly: .read(stages: stages)
            case .writeOnly: .write(stages: stages)
            case .readWrite: .readWrite(stages: stages)
            @unknown default: .readWrite(stages: stages)
            }
        let direct = argument.allocation.map { [PassResourceUsage(resource: $0, access: access)] } ?? []
        let referenced = try (indirect ?? []).map { entry throws(DomainError<MetalPipelineReason>) in
            let resource = entry.resource
            let owner = (resource as? any MTLResource)?.device ?? (resource as? any MTLHeap)?.device
            switch owner {
            case let owner? where owner === device:
                let narrowed: ResourceAccess =
                    switch entry.access {
                    case .read: .read(stages: stages)
                    case .write: .write(stages: stages)
                    case .readWrite: .readWrite(stages: stages)
                    }
                return PassResourceUsage(resource: resource, access: narrowed)
            default: throw .init(subject: label, reason: .invalidPassUsage("Indirect argument '\(binding.name)' references resources outside the rendering device"))
            }
        }
        let value: Pass.Argument =
            switch (argument, stages) {
            case (.threadgroupMemory(let length), .dispatch): .threadgroupMemory(((length - 1) / 16 + 1) * 16)
            default: argument
            }
        return Binding(value: value, index: binding.index, alignment: alignment, usages: direct + referenced)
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

    private static func hasIndirectResources(_ binding: (any MTLBufferBinding)?) -> Bool {
        binding.map { binding in binding.bufferDataType == .struct && binding.bufferStructType == nil && binding.bufferPointerType?.elementStructType() == nil } == true
            || binding?.bufferPointerType?.elementIsArgumentBuffer == true || binding?.bufferStructType.map(containsResources) == true
            || binding?.bufferPointerType?.elementStructType().map(containsResources) == true || binding?.bufferPointerType?.elementArrayType().map(containsResources) == true
    }

    private static func containsResources(_ layout: MTLStructType) -> Bool {
        layout.members.contains { member in isResourceReference(member.dataType) || member.structType().map(containsResources) == true || member.arrayType().map(containsResources) == true }
    }

    private static func containsResources(_ layout: MTLArrayType) -> Bool {
        isResourceReference(layout.elementType) || layout.elementStructType().map(containsResources) == true || layout.element().map(containsResources) == true
    }

    private static func isResourceReference(_ type: MTLDataType) -> Bool {
        switch type {
        case .pointer, .texture, .sampler, .visibleFunctionTable, .intersectionFunctionTable, .primitiveAccelerationStructure, .instanceAccelerationStructure, .tensor: true
        default: false
        }
    }
}
