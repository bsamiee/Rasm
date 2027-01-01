internal import Algorithms
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct FunctionConstantValue: Hashable, Sendable {
    let type: MTLDataType
    private var words = SIMD8<UInt32>.zero

    init(type: MTLDataType, bits: UInt32) {
        self.type = type
        words[0] = type == .bool && bits != 0 ? 1 : bits
    }

    public init<Value: BitwiseCopyable>(_ value: Value, type: MTLDataType) throws(RenderingError) {
        switch (type, value) {
        case (.bool, let integer as any FixedWidthInteger):
            self = .bool(integer.nonzeroBitCount != 0)
            return
        default: break
        }
        self.type = type
        let layout = RecordLayout(type)
        let lane = try RenderingError.require(layout.leaves.first, or: .unmet(.parameters))
        let size = MemoryLayout<Value>.size
        let fits =
            switch Value.self {
            case let vector as any SIMD.Type: vector.scalarCount == layout.leaves.count && (size == layout.size || size == vector.scalarCount.nextPowerOfTwo * lane.length)
            default: size == layout.size
            }
        try RenderingError.require(fits && layout.size > 0 && layout.size <= MemoryLayout.size(ofValue: words), .parameters)
        let bytes = unsafe Span(ofOne: value).bytes.extracting(first: layout.size)
        var storage = MutableSpan(ofOne: &words)
        var target = storage.mutableBytes
        switch (type, lane.scalar) {
        case (_, .integer(let values)) where values == 0...1: bytes.byteOffsets.forEach { index in target[index] = bytes[index] == 0 ? 0 : 1 }
        case (_, .integer), (_, .opaque), (.float, _), (.float2, _), (.float3, _), (.float4, _), (.half, _), (.half2, _), (.half3, _), (.half4, _):
            target.updateSubrange(bytes.byteOffsets, copying: bytes)
        default: throw .unmet(.parameters)
        }
    }

    public static func bool(_ value: Bool) -> Self { Self(type: .bool, bits: value ? 1 : 0) }
    public static func int32(_ value: Int32) -> Self { Self(type: .int, bits: UInt32(bitPattern: value)) }
    public static func uint32(_ value: UInt32) -> Self { Self(type: .uint, bits: value) }
    public static func float(_ value: Float) -> Self { Self(type: .float, bits: value.bitPattern) }

    func set(on constants: MTLFunctionConstantValues, at index: Int) { withUnsafePointer(to: words) { value in unsafe constants.setConstantValue(value, type: type, index: index) } }
}

@MemberwiseInit(.public) public struct FunctionLinkage: Hashable, Sendable {
    @MemberwiseInit(.public) public struct Chain: Hashable, Sendable {
        @MemberwiseInit(.public) public struct Step: Hashable, Sendable, ExpressibleByStringLiteral {
            @Init(label: "_") public var name: String
            public var constants: [Int: FunctionConstantValue] = [:]

            public init(stringLiteral name: String) { self.init(name) }
        }

        public var name: String
        public var steps: [Step]
        public var advance: String? = nil
        public var inputs: Int = 2

        var inputCount: UInt {
            get throws(RenderingError) {
                try RenderingError.require(!steps.isEmpty && !name.isEmpty && inputs > 1, .parameters)
                return UInt(try RenderingError.require(UInt32(exactly: inputs), or: .unmet(.parameters)))
            }
        }

        var functions: [Step] {
            let next = steps.count > 1 ? advance.map { name in Step(name) } : nil
            return Array((steps + [next].compactMap(\.self)).uniqued())
        }

        fileprivate func descriptor(in library: PipelineLibrary) throws(RenderingError) -> MTL4StitchedFunctionDescriptor {
            let count = try inputCount
            let called = functions
            let specialized = called.lazy.filter { !$0.constants.isEmpty }
            let available = (0...).lazy.map { "f\($0)" }.filter { $0 != name && !library.holds($0) }
            let symbols = Dictionary(uniqueKeysWithValues: zip(specialized, available))
            let graph = scheduling_stitching_graph(name, steps.map { symbols[$0] ?? $0.name }, advance, count)
            let descriptor = MTL4StitchedFunctionDescriptor()
            descriptor.functionGraph = try RenderingError.require(graph, or: .unmet(.parameters))
            descriptor.functionDescriptors = called.map { step in library.descriptor(of: step.name, constants: step.constants, specializedName: symbols[step]) }
            return descriptor
        }
    }

    @Init(label: "_") public var functions: [String] = []
    public var chain: Chain? = nil
    public var privateFunctions: [String] = []
    public var groups: [String: [String]] = [:]

    var linked: [String] { functions + privateFunctions }
    var names: [String] { linked + (chain?.functions.map(\.name) ?? []) }

    fileprivate func descriptor(in library: PipelineLibrary) throws(RenderingError) -> MTL4StaticLinkingDescriptor? {
        let stitched: MTL4FunctionDescriptor? = try chain?.descriptor(in: library)
        let exported = functions.map { library.descriptor(of: $0) }
        let hidden = privateFunctions.map { library.descriptor(of: $0) }
        let descriptor = exported.isEmpty && hidden.isEmpty && stitched == nil && groups.isEmpty ? nil : MTL4StaticLinkingDescriptor()
        descriptor?.functionDescriptors = exported + [stitched].compactMap(\.self)
        descriptor?.privateFunctionDescriptors = hidden.isEmpty ? nil : hidden
        lazy var declarations = Dictionary(zip(linked, exported + hidden), uniquingKeysWith: { first, _ in first })
        descriptor?.groups = groups.isEmpty ? nil : groups.mapValues { group in group.compactMap { name in name == chain?.name ? stitched : declarations[name] } }
        return descriptor
    }
}

// --- [REQUESTS] ------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ComputeRequest: Hashable, Sendable {
    @Init(label: "_") public var function: String
    public var constants: [Int: FunctionConstantValue] = [:]
    public var linkage: FunctionLinkage = FunctionLinkage()
    public var binaryFunctions: [String] = []
    public var supportsIndirectCommands: Bool = false
    public var reflects: Bool = true
    public var requiredThreadsPerThreadgroup: SIMD3<Int>? = nil
    public var maxTotalThreadsPerThreadgroup: Int = 0
    public var threadGroupSizeIsMultipleOfThreadExecutionWidth: Bool = false
    public var forwardProgressUsage: MTLForwardProgressUsage = .automatic
    public var contentionRelief: MTLContentionRelief = .automatic
    public var optimizeForPersistentKernel: Bool = false

    var requiredFunctions: [String] { [function] + binaryFunctions + linkage.names }

    func descriptor(in library: PipelineLibrary) throws(RenderingError) -> sending MTL4ComputePipelineDescriptor {
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.label = function
        descriptor.computeFunctionDescriptor = library.descriptor(of: function, constants: constants)
        descriptor.staticLinkingDescriptor = try linkage.descriptor(in: library)
        descriptor.supportBinaryLinking = !binaryFunctions.isEmpty
        descriptor.requiredThreadsPerThreadgroup = MTLSize(requiredThreadsPerThreadgroup ?? .zero)
        descriptor.maxTotalThreadsPerThreadgroup = maxTotalThreadsPerThreadgroup
        descriptor.threadGroupSizeIsMultipleOfThreadExecutionWidth = threadGroupSizeIsMultipleOfThreadExecutionWidth
        descriptor.forwardProgressUsage = forwardProgressUsage
        descriptor.contentionRelief = contentionRelief
        descriptor.optimizeForPersistentKernel = optimizeForPersistentKernel
        descriptor.supportIndirectCommandBuffers = supportsIndirectCommands ? .enabled : .disabled
        descriptor.options = MTL4PipelineOptions(reflection: reflects ? PipelineLibrary.bindingReflection : [])
        return descriptor
    }
}

@MemberwiseInit(.public) public struct ModelRequest: Hashable, Sendable {
    @Init(label: "_") public var function: String = "main"
    public var inputDimensions: [Int: [Int]] = [:]
    public var reflects: Bool = true

    func descriptor(in library: PipelineLibrary) throws(RenderingError) -> sending MTL4MachineLearningPipelineDescriptor {
        let descriptor = MTL4MachineLearningPipelineDescriptor()
        try inputDimensions.forEach { index, dimensions throws(RenderingError) in
            let extents = (0..<ArgumentTablePool.limits.x).contains(index) && dimensions.allSatisfy({ $0 > 0 }) ? MTLTensorExtents(dimensions) : nil
            descriptor.setInputDimensions(try RenderingError.require(extents, or: .unmet(.argument(.buffer(index)))), bufferIndex: index)
        }
        descriptor.label = function
        descriptor.machineLearningFunctionDescriptor = library.descriptor(of: function)
        descriptor.options = MTL4PipelineOptions(reflection: reflects ? .bindingInfo : [])
        return descriptor
    }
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

    @MemberwiseInit(.public) public struct Attachment: Hashable, Sendable {
        public static let unspecialized = Self(.unspecialized, blend: .unspecialized, writeMask: .unspecialized)

        @Init(label: "_") public var format: MTLPixelFormat = .invalid
        public var blend: PipelineBlendMode = .disabled
        public var writeMask: MTLColorWriteMask = .all

        public func hash(into hasher: inout Hasher) {
            hasher.combine(format)
            hasher.combine(blend)
            hasher.combine(writeMask.rawValue)
        }
    }

    @Init(label: "_") public var stages: Stages
    public var fragment: String? = nil
    public var attachments: [Attachment] = []
    public var constants: [Int: FunctionConstantValue] = [:]
    public var geometryConstants: [Int: FunctionConstantValue]? = nil
    public var linkage: FunctionLinkage = FunctionLinkage()
    public var geometryLinkage: FunctionLinkage? = nil
    public var objectLinkage: FunctionLinkage? = nil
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
    var linkages: [FunctionLinkage] { [linkage, geometryLinkage, objectLinkage].compactMap(\.self) }
    var requiredFunctions: [String] { functions + linkages.flatMap(\.names) }
    var label: String { functions.joined(separator: "+") }

    var appliesToStages: Bool {
        switch stages {
        case .vertex: objectLinkage == nil
        case .mesh(_, let object): topology == .unspecified && (object != nil || objectLinkage == nil)
        case .tile:
            self == Self(stages, attachments: attachments, constants: constants, linkage: linkage, sampleCount: sampleCount, reflects: reflects)
                && attachments.allSatisfy { $0 == .unspecialized || $0.blend == .disabled && $0.writeMask == .all }
        }
    }

    private func fill(_ targets: MTL4RenderPipelineColorAttachmentDescriptorArray) { attachments.enumerated().forEach { index, stated in targets[index]?.apply(stated) } }

    private func fill(_ targets: MTLTileRenderPipelineColorAttachmentDescriptorArray) { attachments.enumerated().forEach { index, stated in targets[index].pixelFormat = stated.format } }

    func descriptor(specializing base: any MTLRenderPipelineState) throws(RenderingError) -> sending MTL4PipelineDescriptor {
        let descriptor = base.makeRenderPipelineDescriptorForSpecialization()
        switch (stages, descriptor) {
        case (.vertex, let render as MTL4RenderPipelineDescriptor): fill(render.colorAttachments)
        case (.mesh, let mesh as MTL4MeshRenderPipelineDescriptor): fill(mesh.colorAttachments)
        case (.tile, let tile as MTL4TileRenderPipelineDescriptor): fill(tile.colorAttachments)
        default: throw .unmet(.parameters)
        }
        return descriptor
    }

    func descriptor(in library: PipelineLibrary) throws(RenderingError) -> sending MTL4PipelineDescriptor {
        func geometry(_ name: String) -> MTL4FunctionDescriptor { library.descriptor(of: name, constants: geometryConstants ?? constants) }
        let shaded = fragment.map { library.descriptor(of: $0, constants: constants) }
        let linked = try linkage.descriptor(in: library)
        let vertices = try geometryLinkage?.descriptor(in: library)
        let coverage: MTL4AlphaToCoverageState = coversByAlpha ? .enabled : .disabled
        let alpha: MTL4AlphaToOneState = writesOpaqueAlpha ? .enabled : .disabled
        let mapping: MTL4LogicalToPhysicalColorAttachmentMappingState = mapsAttachments ? .inherited : .identity
        let indirect: MTL4IndirectCommandBufferSupportState = supportsIndirectCommands ? .enabled : .disabled
        let pipeline: MTL4PipelineDescriptor
        switch stages {
        case .vertex(let name):
            let descriptor = MTL4RenderPipelineDescriptor()
            (descriptor.vertexFunctionDescriptor, descriptor.vertexStaticLinkingDescriptor) = (geometry(name), vertices)
            descriptor.inputPrimitiveTopology = topology
            (descriptor.fragmentFunctionDescriptor, descriptor.fragmentStaticLinkingDescriptor) = (shaded, linked)
            (descriptor.rasterSampleCount, descriptor.maxVertexAmplificationCount, descriptor.isRasterizationEnabled) = (sampleCount, amplification, isRasterized)
            (descriptor.alphaToCoverageState, descriptor.alphaToOneState) = (coverage, alpha)
            (descriptor.colorAttachmentMappingState, descriptor.supportIndirectCommandBuffers) = (mapping, indirect)
            fill(descriptor.colorAttachments)
            pipeline = descriptor
        case .mesh(let name, let object):
            let descriptor = MTL4MeshRenderPipelineDescriptor()
            (descriptor.meshFunctionDescriptor, descriptor.meshStaticLinkingDescriptor) = (geometry(name), vertices)
            (descriptor.objectFunctionDescriptor, descriptor.objectStaticLinkingDescriptor) = (object.map(geometry), try objectLinkage?.descriptor(in: library))
            (descriptor.fragmentFunctionDescriptor, descriptor.fragmentStaticLinkingDescriptor) = (shaded, linked)
            (descriptor.rasterSampleCount, descriptor.maxVertexAmplificationCount, descriptor.isRasterizationEnabled) = (sampleCount, amplification, isRasterized)
            (descriptor.alphaToCoverageState, descriptor.alphaToOneState) = (coverage, alpha)
            (descriptor.colorAttachmentMappingState, descriptor.supportIndirectCommandBuffers) = (mapping, indirect)
            fill(descriptor.colorAttachments)
            pipeline = descriptor
        case .tile(let name):
            let descriptor = MTL4TileRenderPipelineDescriptor()
            descriptor.tileFunctionDescriptor = library.descriptor(of: name, constants: constants)
            descriptor.staticLinkingDescriptor = linked
            descriptor.rasterSampleCount = sampleCount
            fill(descriptor.colorAttachments)
            pipeline = descriptor
        }
        pipeline.label = label
        pipeline.options = MTL4PipelineOptions(reflection: reflects ? PipelineLibrary.bindingReflection : [])
        return pipeline
    }
}

public enum PipelineBlendMode: String, Codable, Hashable, Sendable {
    case disabled
    case premultipliedAlpha
    case additive
    case multiplied
    case max
    case unspecialized
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTL4RenderPipelineColorAttachmentDescriptor {
    fileprivate func apply(_ attachment: RenderRequest.Attachment) {
        let (state, source, destination, operation): (MTL4BlendState, MTLBlendFactor, MTLBlendFactor, MTLBlendOperation) =
            switch attachment.blend {
            case .disabled: (.disabled, .one, .zero, .add)
            case .unspecialized: (.unspecialized, .unspecialized, .unspecialized, .unspecialized)
            case .premultipliedAlpha: (.enabled, .one, .oneMinusSourceAlpha, .add)
            case .additive: (.enabled, .one, .one, .add)
            case .multiplied: (.enabled, .destinationColor, .zero, .add)
            case .max: (.enabled, .one, .one, .max)
            }
        pixelFormat = attachment.format
        writeMask = attachment.writeMask
        blendingState = state
        (sourceRGBBlendFactor, sourceAlphaBlendFactor) = (source, source)
        (destinationRGBBlendFactor, destinationAlphaBlendFactor) = (destination, destination)
        (rgbBlendOperation, alphaBlendOperation) = (operation, operation)
    }
}

extension MTL4PipelineOptions {
    package convenience init(reflection: MTL4ShaderReflection) {
        self.init()
        shaderReflection = reflection
        shaderValidation = .enabled
    }
}
