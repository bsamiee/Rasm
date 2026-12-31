internal import Algorithms
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

// --- [SPECIALIZATION]

public struct FunctionConstantValue: Hashable, Sendable {
    let type: MTLDataType
    private var words = SIMD8<UInt32>.zero

    init(type: MTLDataType, bits: UInt32) {
        self.type = type
        words[0] = type == .bool ? min(bits, 1) : bits
    }

    public init<Value: BitwiseCopyable>(_ value: Value, type: MTLDataType) throws(RenderingError) {
        let layout = RecordLayout(type)
        let isTruth = layout.leaves.first?.scalar == .integer(0...1)
        try RenderingError.require(layout.size > 0 && [layout.size, layout.size.nextPowerOfTwo].contains(MemoryLayout<Value>.size) && layout.size <= MemoryLayout.size(ofValue: words), .parameters)
        self.type = type
        withUnsafeMutableBytes(of: &words) { held in withUnsafeBytes(of: value) { given in (0..<layout.size).forEach { index in unsafe held[index] = isTruth ? min(given[index], 1) : given[index] } } }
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

        var functions: [Step] {
            let next = steps.count > 1 ? advance.map { name in Step(name) } : nil
            return Array((steps + [next].compactMap(\.self)).uniqued())
        }

        fileprivate func symbols(beside linked: [String]) -> [Step: String] {
            let longest = (linked + [name] + functions.map(\.name)).lazy.map(\.utf8.count).max() ?? 0
            let specialized = functions.filter { step in !step.constants.isEmpty }
            return Dictionary(uniqueKeysWithValues: specialized.enumerated().map { index, step in (step, "f\(index)" + String(repeating: "_", count: longest)) })
        }
    }

    @Init(label: "_") public var functions: [String] = []
    public var chain: Chain? = nil

    var names: [String] { functions + (chain?.functions.map(\.name) ?? []) }

    fileprivate func descriptor(in library: PipelineLibrary) -> MTL4StaticLinkingDescriptor? {
        let stitched = chain.map { chain -> MTL4FunctionDescriptor in
            let descriptor = MTL4StitchedFunctionDescriptor()
            let symbols = chain.symbols(beside: functions)
            descriptor.functionGraph = scheduling_stitching_graph(chain.name, chain.steps.map { step in symbols[step] ?? step.name }, chain.advance, UInt(chain.inputs))
            descriptor.functionDescriptors = chain.functions.map { step in library.descriptor(of: step.name, constants: step.constants, specializedName: symbols[step]) }
            return descriptor
        }
        let descriptor = MTL4StaticLinkingDescriptor()
        descriptor.functionDescriptors = functions.map { name in library.descriptor(of: name) } + [stitched].compactMap(\.self)
        return names.isEmpty ? nil : descriptor
    }
}

// --- [REQUESTS]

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

    func descriptor(in library: PipelineLibrary) -> sending MTL4ComputePipelineDescriptor {
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.label = function
        descriptor.computeFunctionDescriptor = library.descriptor(of: function, constants: constants)
        descriptor.staticLinkingDescriptor = linkage.descriptor(in: library)
        descriptor.supportBinaryLinking = !binaryFunctions.isEmpty
        requiredThreadsPerThreadgroup.map { size in descriptor.requiredThreadsPerThreadgroup = MTLSize(size) }
        descriptor.maxTotalThreadsPerThreadgroup = maxTotalThreadsPerThreadgroup
        descriptor.threadGroupSizeIsMultipleOfThreadExecutionWidth = threadGroupSizeIsMultipleOfThreadExecutionWidth
        descriptor.forwardProgressUsage = forwardProgressUsage
        descriptor.contentionRelief = contentionRelief
        descriptor.optimizeForPersistentKernel = optimizeForPersistentKernel
        descriptor.supportIndirectCommandBuffers = supportsIndirectCommands ? .enabled : .disabled
        descriptor.options = MTL4PipelineOptions(reflects: reflects)
        return descriptor
    }
}

@MemberwiseInit(.public) public struct ModelRequest: Hashable, Sendable {
    @Init(label: "_") public var function: String = "main"
    public var inputDimensions: [Int: [Int]] = [:]
    public var reflects: Bool = true

    func descriptor(in library: PipelineLibrary) throws(RenderingError) -> sending MTL4MachineLearningPipelineDescriptor {
        let extents = try inputDimensions.map { index, dimensions throws(RenderingError) -> (index: Int, extents: MTLTensorExtents) in
            switch (0..<ArgumentTablePool.limits.x).contains(index) && dimensions.allSatisfy({ $0 > 0 }) ? MTLTensorExtents(dimensions) : nil {
            case let extents?: (index, extents)
            case nil: throw .unmet(.argument(.buffer(index)))
            }
        }
        let descriptor = MTL4MachineLearningPipelineDescriptor()
        descriptor.label = function
        descriptor.machineLearningFunctionDescriptor = library.descriptor(of: function)
        descriptor.options = MTL4PipelineOptions(reflection: reflects ? .bindingInfo : [])
        extents.forEach { index, extents in descriptor.setInputDimensions(extents, bufferIndex: index) }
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

    public struct Attachment: Hashable, Sendable {
        public static let unspecialized = Self(.unspecialized, blend: .unspecialized, writeMask: .unspecialized)

        public var format: MTLPixelFormat
        public var blend: PipelineBlendMode
        private var channels: UInt

        public init(_ format: MTLPixelFormat = .invalid, blend: PipelineBlendMode = .disabled, writeMask: MTLColorWriteMask = .all) {
            self.format = format
            self.blend = blend
            channels = writeMask.rawValue
        }

        public var writeMask: MTLColorWriteMask {
            get { MTLColorWriteMask(rawValue: channels) }
            set { channels = newValue.rawValue }
        }
    }

    @Init(label: "_") public var stages: Stages
    public var fragment: String? = nil
    public var attachments: [Attachment] = []
    public var constants: [Int: FunctionConstantValue] = [:]
    public var geometryConstants: [Int: FunctionConstantValue]? = nil
    public var linkage: FunctionLinkage = FunctionLinkage()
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
    var requiredFunctions: [String] { functions + linkage.names }
    var label: String { functions.joined(separator: "+") }

    var applicable: Self {
        var request = self
        switch stages {
        case .vertex: ()
        case .mesh: request.topology = .unspecified
        case .tile:
            request = Self(stages, attachments: attachments.map { attachment in Attachment(attachment.format) }, constants: constants, linkage: linkage, sampleCount: sampleCount, reflects: reflects)
        }
        return request
    }

    func descriptor(in library: PipelineLibrary) -> sending MTL4PipelineDescriptor {
        func function(_ name: String, _ constants: [Int: FunctionConstantValue]) -> MTL4FunctionDescriptor { library.descriptor(of: name, constants: constants) }
        func fill(_ targets: MTL4RenderPipelineColorAttachmentDescriptorArray) {
            attachments.enumerated().forEach { index, stated in
                targets[index]?.pixelFormat = stated.format
                targets[index]?.writeMask = stated.writeMask
                targets[index].map(stated.blend.apply)
            }
        }
        let geometry = geometryConstants ?? constants
        let shaded = fragment.map { name in function(name, constants) }
        let linked = linkage.descriptor(in: library)
        let pipeline: MTL4PipelineDescriptor
        switch stages {
        case .vertex(let name):
            let descriptor = MTL4RenderPipelineDescriptor()
            descriptor.vertexFunctionDescriptor = function(name, geometry)
            descriptor.fragmentFunctionDescriptor = shaded
            descriptor.fragmentStaticLinkingDescriptor = linked
            descriptor.rasterSampleCount = sampleCount
            descriptor.inputPrimitiveTopology = topology
            descriptor.maxVertexAmplificationCount = amplification
            descriptor.alphaToCoverageState = coversByAlpha ? .enabled : .disabled
            descriptor.alphaToOneState = writesOpaqueAlpha ? .enabled : .disabled
            descriptor.isRasterizationEnabled = isRasterized
            descriptor.colorAttachmentMappingState = mapsAttachments ? .inherited : .identity
            descriptor.supportIndirectCommandBuffers = supportsIndirectCommands ? .enabled : .disabled
            fill(descriptor.colorAttachments)
            pipeline = descriptor
        case .mesh(let name, let object):
            let descriptor = MTL4MeshRenderPipelineDescriptor()
            descriptor.meshFunctionDescriptor = function(name, geometry)
            descriptor.objectFunctionDescriptor = object.map { name in function(name, geometry) }
            descriptor.fragmentFunctionDescriptor = shaded
            descriptor.fragmentStaticLinkingDescriptor = linked
            descriptor.rasterSampleCount = sampleCount
            descriptor.maxVertexAmplificationCount = amplification
            descriptor.alphaToCoverageState = coversByAlpha ? .enabled : .disabled
            descriptor.alphaToOneState = writesOpaqueAlpha ? .enabled : .disabled
            descriptor.isRasterizationEnabled = isRasterized
            descriptor.colorAttachmentMappingState = mapsAttachments ? .inherited : .identity
            descriptor.supportIndirectCommandBuffers = supportsIndirectCommands ? .enabled : .disabled
            fill(descriptor.colorAttachments)
            pipeline = descriptor
        case .tile(let name):
            let descriptor = MTL4TileRenderPipelineDescriptor()
            descriptor.tileFunctionDescriptor = function(name, constants)
            descriptor.staticLinkingDescriptor = linked
            descriptor.rasterSampleCount = sampleCount
            attachments.enumerated().forEach { index, stated in descriptor.colorAttachments[index].pixelFormat = stated.format }
            pipeline = descriptor
        }
        pipeline.label = label
        pipeline.options = MTL4PipelineOptions(reflects: reflects)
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

    fileprivate func apply(to attachment: MTL4RenderPipelineColorAttachmentDescriptor) {
        let (state, source, destination, operation): (MTL4BlendState, MTLBlendFactor, MTLBlendFactor, MTLBlendOperation) =
            switch self {
            case .disabled: (.disabled, .one, .zero, .add)
            case .unspecialized: (.unspecialized, .one, .zero, .add)
            case .premultipliedAlpha: (.enabled, .one, .oneMinusSourceAlpha, .add)
            case .additive: (.enabled, .one, .one, .add)
            case .multiplied: (.enabled, .zero, .sourceColor, .add)
            case .max: (.enabled, .one, .one, .max)
            }
        attachment.blendingState = state
        (attachment.sourceRGBBlendFactor, attachment.sourceAlphaBlendFactor) = (source, source)
        (attachment.destinationRGBBlendFactor, attachment.destinationAlphaBlendFactor) = (destination, destination)
        (attachment.rgbBlendOperation, attachment.alphaBlendOperation) = (operation, operation)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTL4PipelineOptions {
    package convenience init(reflection: MTL4ShaderReflection) {
        self.init()
        shaderReflection = reflection
        shaderValidation = .enabled
    }

    fileprivate convenience init(reflects: Bool) { self.init(reflection: reflects ? PipelineLibrary.bindingReflection : []) }
}
