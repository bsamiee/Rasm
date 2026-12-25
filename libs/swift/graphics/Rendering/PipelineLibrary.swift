internal import Algorithms
internal import Concurrency
internal import Containers
public import Foundation
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [VALUES] --------------------------------------------------------------------------

let maximumColorAttachmentCount = 8

// --- [TYPES] ---------------------------------------------------------------------------

public enum FunctionConstantValue: Hashable, Sendable {
    case bool(Bool)
    case int32(Int32)
    case uint32(UInt32)
    case float(Float)

    private var representation: (type: MTLDataType, bits: UInt32) {
        switch self {
        case .bool(let value): (.bool, value ? 1 : 0)
        case .int32(let value): (.int, UInt32(bitPattern: value))
        case .uint32(let value): (.uint, value)
        case .float(let value): (.float, value.bitPattern)
        }
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.representation == rhs.representation }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(representation.type)
        hasher.combine(representation.bits)
    }
}

public enum PipelineBlendMode: Hashable, Sendable {
    case disabled
    case premultipliedAlpha
    case additive
    case max
    case unspecialized

    private var blendTraits: (destination: MTLBlendFactor, operation: MTLBlendOperation)? {
        switch self {
        case .disabled, .unspecialized: nil
        case .premultipliedAlpha: (.oneMinusSourceAlpha, .add)
        case .additive: (.one, .add)
        case .max: (.one, .max)
        }
    }

    package func apply(to attachment: MTL4RenderPipelineColorAttachmentDescriptor) {
        switch blendTraits {
        case .none: attachment.blendingState = self == .unspecialized ? .unspecialized : .disabled
        case .some(let traits):
            attachment.blendingState = .enabled
            attachment.sourceRGBBlendFactor = .one
            attachment.destinationRGBBlendFactor = traits.destination
            attachment.rgbBlendOperation = traits.operation
            attachment.sourceAlphaBlendFactor = .one
            attachment.destinationAlphaBlendFactor = traits.destination
            attachment.alphaBlendOperation = traits.operation
        }
    }
}

public struct FunctionConstants: Hashable, Sendable, ExpressibleByDictionaryLiteral {
    public private(set) var values: [Int: FunctionConstantValue]

    public init(_ values: [Int: FunctionConstantValue] = [:]) { self.values = values }

    public init(dictionaryLiteral elements: (Int, FunctionConstantValue)...) { self.values = Dictionary(elements, uniquingKeysWith: { _, latest in latest }) }

    public var isEmpty: Bool { values.isEmpty }

    public subscript(index: Int) -> FunctionConstantValue? {
        get { values[index] }
        set { values[index] = newValue }
    }

    public mutating func set(_ value: FunctionConstantValue, at index: Int) { values[index] = value }

    package func makeMTLFunctionConstantValues() -> MTLFunctionConstantValues {
        let constants = MTLFunctionConstantValues()
        values.forEach { index, value in
            switch value {
            case .bool(var flag): withUnsafePointer(to: &flag) { ptr in unsafe constants.setConstantValue(ptr, type: .bool, index: index) }
            case .int32(var scalar): withUnsafePointer(to: &scalar) { ptr in unsafe constants.setConstantValue(ptr, type: .int, index: index) }
            case .uint32(var scalar): withUnsafePointer(to: &scalar) { ptr in unsafe constants.setConstantValue(ptr, type: .uint, index: index) }
            case .float(var scalar): withUnsafePointer(to: &scalar) { ptr in unsafe constants.setConstantValue(ptr, type: .float, index: index) }
            }
        }
        return constants
    }
}

public enum ComputeLinkage: Hashable, Sendable {
    case unlinked
    case staticFunctions([String])
    case binaryFunctions([String])

    fileprivate var functions: [String] {
        switch self {
        case .unlinked: []
        case .staticFunctions(let names), .binaryFunctions(let names): names
        }
    }
}

private struct ComputePipelineKey: Hashable {
    let functionName: String
    let linkage: ComputeLinkage
    let supportIndirectCommandBuffers: Bool
    let reflectionRawValue: UInt
    let constants: FunctionConstants?
}

private struct RenderColorAttachment: Hashable {
    let pixelFormat: MTLPixelFormat
    let blendMode: PipelineBlendMode
    let writeMaskRawValue: UInt
}

private struct RenderPipelineKey: Hashable {
    let vertexFunction: String
    let fragmentFunction: String
    let attachments: [RenderColorAttachment]
    let rasterSampleCount: Int
    let vertexConstants: FunctionConstants?
    let fragmentConstants: FunctionConstants?
    let supportIndirectCommandBuffers: Bool
    let colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState
    let reflectionRawValue: UInt

    var label: String { "\(vertexFunction)+\(fragmentFunction)" }
}

private struct AttachmentSpecializationKey: Hashable {
    let pixelFormatRawValue: UInt
    let blendingStateRawValue: Int
    let sourceRGBBlendFactorRawValue: UInt
    let destinationRGBBlendFactorRawValue: UInt
    let rgbBlendOperationRawValue: UInt
    let sourceAlphaBlendFactorRawValue: UInt
    let destinationAlphaBlendFactorRawValue: UInt
    let alphaBlendOperationRawValue: UInt
    let writeMaskRawValue: UInt

    init(_ attachment: MTL4RenderPipelineColorAttachmentDescriptor) {
        self.pixelFormatRawValue = attachment.pixelFormat.rawValue
        self.blendingStateRawValue = attachment.blendingState.rawValue
        self.sourceRGBBlendFactorRawValue = attachment.sourceRGBBlendFactor.rawValue
        self.destinationRGBBlendFactorRawValue = attachment.destinationRGBBlendFactor.rawValue
        self.rgbBlendOperationRawValue = attachment.rgbBlendOperation.rawValue
        self.sourceAlphaBlendFactorRawValue = attachment.sourceAlphaBlendFactor.rawValue
        self.destinationAlphaBlendFactorRawValue = attachment.destinationAlphaBlendFactor.rawValue
        self.alphaBlendOperationRawValue = attachment.alphaBlendOperation.rawValue
        self.writeMaskRawValue = attachment.writeMask.rawValue
    }
}

private struct SpecializationKey: Hashable {
    let basePipelineID: ObjectIdentifier
    let rasterSampleCount: Int
    let alphaToCoverageStateRawValue: Int
    let alphaToOneStateRawValue: Int
    let isRasterizationEnabled: Bool
    let maxVertexAmplificationCount: Int
    let inputPrimitiveTopologyRawValue: UInt
    let colorAttachmentMappingStateRawValue: Int
    let supportIndirectCommandBuffersRawValue: Int
    let reflectionRawValue: UInt
    let shaderValidationRawValue: Int
    let colorAttachments: [AttachmentSpecializationKey?]

    init(basePipeline: any MTLRenderPipelineState, descriptor: MTL4RenderPipelineDescriptor) {
        self.basePipelineID = ObjectIdentifier(basePipeline)
        self.rasterSampleCount = descriptor.rasterSampleCount
        self.alphaToCoverageStateRawValue = descriptor.alphaToCoverageState.rawValue
        self.alphaToOneStateRawValue = descriptor.alphaToOneState.rawValue
        self.isRasterizationEnabled = descriptor.isRasterizationEnabled
        self.maxVertexAmplificationCount = descriptor.maxVertexAmplificationCount
        self.inputPrimitiveTopologyRawValue = descriptor.inputPrimitiveTopology.rawValue
        self.colorAttachmentMappingStateRawValue = descriptor.colorAttachmentMappingState.rawValue
        self.supportIndirectCommandBuffersRawValue = descriptor.supportIndirectCommandBuffers.rawValue
        self.reflectionRawValue = descriptor.options?.shaderReflection.rawValue ?? 0
        self.shaderValidationRawValue = descriptor.options?.shaderValidation.rawValue ?? MTLShaderValidation.default.rawValue
        self.colorAttachments = (0..<maximumColorAttachmentCount).map { index in descriptor.colorAttachments[index].map(AttachmentSpecializationKey.init) }
    }
}

private struct MachineLearningPipelineKey: Hashable {
    let functionName: String
    let inputDimensions: [Int: [Int]]
    let reflectionRawValue: UInt
}

struct PipelineCache<Key: Hashable & Sendable, Value: Sendable>: ~Copyable, Sendable {
    private enum Entry: Sendable {
        case compiling(Task<Result<Value, RenderingError>, Never>)
        case ready(Value)
    }

    private let entries: Mutex<BoundedCache<Key, Entry>>

    init(limit: Int? = nil) { entries = Mutex(BoundedCache(capacity: limit)) }

    var keys: [Key] { entries.withLock { $0.keys } }

    func value(for key: Key, start: () -> Task<Result<Value, RenderingError>, Never>) async throws(RenderingError) -> Value {
        let entry = entries.withLock { cache in
            switch cache[key] {
            case let current?: return current
            case nil:
                let pending = Entry.compiling(start())
                cache[key] = pending
                return pending
            }
        }
        switch entry {
        case .ready(let value): return value
        case .compiling(let task):
            let outcome = await task.value
            let resolved = entries.withLock { cache -> Result<Value, RenderingError> in
                switch cache[key] {
                case .ready(let value): return .success(value)
                case .compiling(let current) where current == task:
                    cache[key] =
                        switch outcome {
                        case .success(let value): .ready(value)
                        case .failure: nil
                        }
                default: ()
                }
                return outcome
            }
            return try resolved.get()
        }
    }

    func value(for key: Key, named label: String, prepared: Bool, compile: () throws(RenderingError) -> Value) throws(RenderingError) -> Value {
        switch entries.withLock({ $0[key] }) {
        case .ready(let value): return value
        case _ where prepared: throw .unmet(.preparedPipeline(label))
        default:
            let pipeline = try compile()
            return entries.withLock { cache in
                switch cache[key] {
                case .ready(let current): return current
                case .compiling: return pipeline
                case nil:
                    cache[key] = .ready(pipeline)
                    return pipeline
                }
            }
        }
    }
}

public actor PipelineLibrary {
    public static let bindingReflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]

    public nonisolated let device: any MTLDevice
    public nonisolated let library: any MTLLibrary
    private nonisolated let functionNames: Set<String>
    private nonisolated let compiler: any MTL4Compiler
    private nonisolated let archivingCompiler: (any MTL4Compiler)?
    private let serializer: (any MTL4PipelineDataSetSerializer)?
    private nonisolated let lookupArchives: Mutex<[any MTL4Archive]>
    private nonisolated let computeCache = PipelineCache<ComputePipelineKey, any MTLComputePipelineState>()
    private nonisolated let renderCache = PipelineCache<RenderPipelineKey, any MTLRenderPipelineState>()
    private let specializedRenderCache = PipelineCache<SpecializationKey, (base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState)>()
    private let mlCache = PipelineCache<MachineLearningPipelineKey, any MTL4MachineLearningPipelineState>()
    nonisolated let colorPrograms = PipelineCache<[String], any MTLComputePipelineState>(limit: 64)

    public init(device: any MTLDevice, bundle: ShaderBundle? = nil, capture: MTL4PipelineDataSetSerializerConfiguration = [], lookupArchives: [any MTL4Archive] = []) throws(RenderingError) {
        let bundle = bundle ?? .rendering
        try self.init(device: device, library: Self.loadEffectsLibrary(device: device, bundle: bundle), digest: bundle.digest, capture: capture, lookupArchives: lookupArchives)
    }

    public init(
        device: any MTLDevice, library: any MTLLibrary, digest: UInt64? = nil, capture: MTL4PipelineDataSetSerializerConfiguration = [], lookupArchives: [any MTL4Archive] = []
    ) throws(RenderingError) {
        let functionNames = Set(library.functionNames)
        switch ShaderBundle.refusal(of: functionNames, for: digest) {
        case _ where !device.supportsFamily(.metal4): throw .metal4Unsupported
        case _ where library.device !== device: throw .unmet(.sameDevice)
        case let refusal?: throw .unmet(refusal)
        case nil: ()
        }
        let compilerDescriptor = MTL4CompilerDescriptor()
        compilerDescriptor.label = "MetalPipeline.Compiler"
        let compilerFailure: (NSError) -> RenderingError = { error in .creationFailed(.compiler, error) }
        let compiler = try RenderingError.bridging(as: compilerFailure) { try device.makeCompiler(descriptor: compilerDescriptor) }
        let archiveConfiguration: MTL4PipelineDataSetSerializerConfiguration? = capture.isEmpty ? nil : capture
        let archiveFailure: (NSError) -> RenderingError = { error in .creationFailed(.pipelineArchive, error) }
        let archivePair: (compiler: any MTL4Compiler, serializer: any MTL4PipelineDataSetSerializer)? = try archiveConfiguration.map { configuration throws(RenderingError) in
            try RenderingError.bridging(as: archiveFailure) {
                let serializerDescriptor = MTL4PipelineDataSetSerializerDescriptor()
                serializerDescriptor.configuration = configuration
                let createdSerializer = device.makePipelineDataSetSerializer(descriptor: serializerDescriptor)
                let archiveDescriptor = MTL4CompilerDescriptor()
                archiveDescriptor.label = "MetalPipeline.ArchivingCompiler"
                archiveDescriptor.pipelineDataSetSerializer = createdSerializer
                return (try device.makeCompiler(descriptor: archiveDescriptor), createdSerializer)
            }
        }
        self.device = device
        self.library = library
        self.functionNames = functionNames
        self.compiler = compiler
        self.archivingCompiler = archivePair?.compiler
        self.serializer = archivePair?.serializer
        self.lookupArchives = Mutex(lookupArchives)
    }

    public static func loadEffectsLibrary(device: any MTLDevice, bundle: ShaderBundle? = nil) throws(RenderingError) -> any MTLLibrary {
        let bundle = bundle ?? .rendering
        let resources = bundle.resources
        let mapError: (NSError) -> RenderingError = { error in .libraryNotFound(resources.bundleURL, error) }
        let library = try RenderingError.bridging(as: mapError) { try device.makeDefaultLibrary(bundle: resources) }
        switch ShaderBundle.refusal(of: library.functionNames, for: bundle.digest) {
        case let refusal?: throw .unmet(refusal)
        case nil: return library
        }
    }

    package nonisolated var unusedFunctionNames: Set<String> {
        let computed = computeCache.keys.flatMap { [$0.functionName] + $0.linkage.functions }
        let rendered = renderCache.keys.flatMap { [$0.vertexFunction, $0.fragmentFunction] }
        return functionNames.subtracting(computed).subtracting(rendered)
    }

    // --- [ARCHIVES]

    public func loadArchive(at url: URL) throws(RenderingError) {
        let mapError: (NSError) -> RenderingError = { error in .archiveSerializationFailed(url, error) }
        let archive = try RenderingError.bridging(as: mapError) { try device.makeArchive(url: url) }
        lookupArchives.withLock { $0.append(archive) }
    }

    public func serializeArchive(to url: URL) throws(RenderingError) {
        let mapError: (NSError) -> RenderingError = { error in .archiveSerializationFailed(url, error) }
        switch serializer {
        case let serializer?: try RenderingError.bridging(as: mapError) { try serializer.serializeAsArchiveAndFlush(url: url) }
        case nil: throw .unavailable(.pipelineSerializer)
        }
    }

    public func serializePipelineScript(to url: URL) throws(RenderingError) {
        let mapError: (NSError) -> RenderingError = { .archiveSerializationFailed(url, $0) }
        switch serializer {
        case let serializer?: try RenderingError.bridging(as: mapError) { try serializer.serializeAsPipelinesScript().write(to: url, options: .atomic) }
        case nil: throw .unavailable(.pipelineSerializer)
        }
    }

    // --- [COMPUTE]

    public func computePipeline(
        functionName: String, constantValues: FunctionConstants? = nil, linkage: ComputeLinkage = .unlinked, supportIndirectCommandBuffers: Bool = false, reflection: MTL4ShaderReflection = []
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        try validateFunctionNames(chain(CollectionOfOne(functionName), linkage.functions))
        let linkage: ComputeLinkage =
            switch linkage {
            case .binaryFunctions(let names) where device.isCaptured: .staticFunctions(names)
            default: linkage
            }
        let key = ComputePipelineKey(
            functionName: functionName, linkage: linkage, supportIndirectCommandBuffers: supportIndirectCommandBuffers, reflectionRawValue: reflection.rawValue,
            constants: try Self.validatedConstants(constantValues))
        let activeCompiler = functionName == TimestampPrimer.functionName ? compiler : (archivingCompiler ?? compiler)
        let archives = lookupArchives.withLock { $0 }
        return try await computeCache.value(for: key) { [library] in
            Self.launch { () async throws(RenderingError) in try await Self.compileComputePipeline(key, library: library, compiler: activeCompiler, archives: archives) }
        }
    }

    package nonisolated func directComputePipeline(
        functionName: String, constants: FunctionConstants, reflection: MTL4ShaderReflection = [], prepared: Bool = false
    ) throws(RenderingError) -> any MTLComputePipelineState {
        let key = ComputePipelineKey(
            functionName: functionName, linkage: .unlinked, supportIndirectCommandBuffers: false, reflectionRawValue: reflection.rawValue, constants: try Self.validatedConstants(constants))
        return try computeCache.value(for: key, named: functionName, prepared: prepared) { () throws(RenderingError) in
            try validateFunctionNames(CollectionOfOne(functionName))
            let descriptor = Self.makeComputePipelineDescriptor(key, library: library)
            let mapError: (NSError) -> RenderingError = { error in .pipelineCompilationFailed(functionName, error) }
            let options = Self.makeTaskOptions(archives: lookupArchives.withLock { $0 })
            let activeCompiler = functionName == TimestampPrimer.functionName ? compiler : (archivingCompiler ?? compiler)
            return try RenderingError.bridging(as: mapError) { try activeCompiler.makeComputePipelineState(descriptor: descriptor, compilerTaskOptions: options) }
        }
    }

    public func vectorComputePipeline(coverage: VectorCoverage = .init(), reflection: MTL4ShaderReflection = []) async throws(RenderingError) -> any MTLComputePipelineState {
        try await computePipeline(functionName: "vector_resolve_compute", constantValues: coverage.functionConstants, reflection: reflection)
    }

    public func stitchedComputePipeline(
        graph: sending MTLFunctionStitchingGraph, functions: [String], linkedTo function: String? = nil, label: String? = nil, supportIndirectCommandBuffers: Bool = false,
        reflection: MTL4ShaderReflection = []
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        try validateFunctionNames(chain(functions, CollectionOfOne(function).lazy.compactMap(\.self)))
        let resolvedLabel = label ?? function ?? graph.functionName
        let stitched = MTL4StitchedFunctionDescriptor()
        stitched.functionGraph = graph
        stitched.functionDescriptors = functions.map { name in Self.makeFunctionDescriptor(library: library, name: name, constantValues: nil) }
        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.label = resolvedLabel
        switch function {
        case let base?:
            pipelineDescriptor.computeFunctionDescriptor = Self.makeFunctionDescriptor(library: library, name: base, constantValues: nil)
            let linkage = MTL4StaticLinkingDescriptor()
            linkage.functionDescriptors = [stitched]
            pipelineDescriptor.staticLinkingDescriptor = linkage
        case nil: pipelineDescriptor.computeFunctionDescriptor = stitched
        }
        pipelineDescriptor.supportIndirectCommandBuffers = supportIndirectCommandBuffers ? .enabled : .disabled
        pipelineDescriptor.options = MTL4PipelineOptions(reflection: reflection)
        let activeCompiler = archivingCompiler ?? compiler
        let taskOptions = Self.makeTaskOptions(archives: lookupArchives.withLock { $0 })
        return try await Self.compileCompute(compiler: activeCompiler, descriptor: pipelineDescriptor, taskOptions: taskOptions, label: resolvedLabel)
    }

    public func reflectComputeBindings(functionName: String) async throws(RenderingError) -> [any MTLBinding] {
        let pipeline = try await computePipeline(functionName: functionName, reflection: [.bindingInfo, .bufferTypeInfo])
        return pipeline.reflection?.bindings ?? []
    }

    public func makeTimestampPrimer() async throws(RenderingError) -> TimestampPrimer {
        let pipeline = try await computePipeline(functionName: TimestampPrimer.functionName)
        return TimestampPrimer(pipeline: pipeline)
    }

    private nonisolated static func compileComputePipeline(
        _ key: ComputePipelineKey, library: any MTLLibrary, compiler: any MTL4Compiler, archives: [any MTL4Archive]
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        let descriptor = makeComputePipelineDescriptor(key, library: library)
        let dynamicLinking: MTL4PipelineStageDynamicLinkingDescriptor?
        switch key.linkage {
        case .unlinked: dynamicLinking = nil
        case .staticFunctions(let functions):
            let staticLinking = MTL4StaticLinkingDescriptor()
            staticLinking.functionDescriptors = functions.map { makeFunctionDescriptor(library: library, name: $0, constantValues: nil) }
            descriptor.staticLinkingDescriptor = staticLinking
            dynamicLinking = nil
        case .binaryFunctions(let functions):
            descriptor.supportBinaryLinking = true
            dynamicLinking = try await makeDynamicLinkingDescriptor(functionNames: functions, library: library, compiler: compiler, lookupArchives: archives)
        }

        return try await compileCompute(compiler: compiler, descriptor: descriptor, taskOptions: makeTaskOptions(archives: archives), label: key.functionName, dynamicLinking: dynamicLinking)
    }

    private nonisolated static func makeComputePipelineDescriptor(_ key: ComputePipelineKey, library: any MTLLibrary) -> sending MTL4ComputePipelineDescriptor {
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.label = key.functionName
        descriptor.computeFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.functionName, constantValues: key.constants)
        descriptor.supportIndirectCommandBuffers = key.supportIndirectCommandBuffers ? .enabled : .disabled
        descriptor.options = MTL4PipelineOptions(reflection: MTL4ShaderReflection(rawValue: key.reflectionRawValue))
        return descriptor
    }

    private static func makeDynamicLinkingDescriptor(
        functionNames: [String], library: any MTLLibrary, compiler: any MTL4Compiler, lookupArchives: [any MTL4Archive]
    ) async throws(RenderingError) -> sending MTL4PipelineStageDynamicLinkingDescriptor {
        let binaryFunctions = try await functionNames.concurrentMap(maxConcurrent: 1) { functionName async throws(RenderingError) -> any MTL4BinaryFunction in
            let descriptor = MTL4BinaryFunctionDescriptor()
            descriptor.name = functionName
            descriptor.functionDescriptor = makeFunctionDescriptor(library: library, name: functionName, constantValues: nil)
            do { return try await compiler.makeBinaryFunction(descriptor: descriptor, compilerTaskOptions: makeTaskOptions(archives: lookupArchives)) } catch {
                throw .pipelineCompilationFailed(functionName, error as NSError)
            }
        }
        let linking = MTL4PipelineStageDynamicLinkingDescriptor()
        linking.binaryLinkedFunctions = binaryFunctions
        return linking
    }

    private nonisolated static func compileCompute(
        compiler: any MTL4Compiler, descriptor: sending MTL4ComputePipelineDescriptor, taskOptions: sending MTL4CompilerTaskOptions?, label: String,
        dynamicLinking: sending MTL4PipelineStageDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        do {
            return switch compiler.pipelineDataSetSerializer {
            case nil: try await compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: dynamicLinking, compilerTaskOptions: taskOptions)
            case .some: try autoreleasepool { try compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: dynamicLinking, compilerTaskOptions: taskOptions) }
            }
        } catch { throw .pipelineCompilationFailed(label, error as NSError) }
    }

    // --- [RENDER]

    public func renderPipeline(
        vertexFunction: String, fragmentFunction: String, colorPixelFormats: [MTLPixelFormat], blendModes: [PipelineBlendMode] = [], rasterSampleCount: Int = 1, writeMasks: [MTLColorWriteMask] = [],
        functionConstants: FunctionConstants? = nil, vertexConstants: FunctionConstants? = nil, unspecialized: Bool = false, supportIndirectCommandBuffers: Bool = false,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState = .identity, reflection: MTL4ShaderReflection = []
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        try validateFunctionNames([vertexFunction, fragmentFunction])
        let key = try renderKey(
            vertexFunction: vertexFunction, fragmentFunction: fragmentFunction, colorPixelFormats: colorPixelFormats, blendModes: blendModes, rasterSampleCount: rasterSampleCount,
            writeMasks: writeMasks, functionConstants: functionConstants, vertexConstants: vertexConstants, reflection: reflection, unspecialized: unspecialized,
            supportIndirectCommandBuffers: supportIndirectCommandBuffers, colorAttachmentMappingState: colorAttachmentMappingState)
        let activeCompiler = archivingCompiler ?? compiler
        let archives = lookupArchives.withLock { $0 }
        return try await renderCache.value(for: key) { [library] in
            Self.launch { () async throws(RenderingError) in try await Self.compileRenderPipeline(key, library: library, compiler: activeCompiler, archives: archives) }
        }
    }

    public func renderPipeline(
        descriptor: sending MTL4PipelineDescriptor, label: String, reflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        descriptor.label = descriptor.label ?? label
        let options = descriptor.options ?? MTL4PipelineOptions(reflection: [])
        options.shaderReflection.formUnion(reflection)
        descriptor.options = options
        return try await Self.compileRender(descriptor, label: label, compiler: archivingCompiler ?? compiler, archives: lookupArchives.withLock { $0 })
    }

    package nonisolated func directRenderPipeline(
        vertex: String, fragment: String, colorPixelFormats: [MTLPixelFormat], blendModes: [PipelineBlendMode] = [], rasterSampleCount: Int = 1, writeMasks: [MTLColorWriteMask] = [],
        functionConstants: FunctionConstants? = nil, vertexConstants: FunctionConstants? = nil, reflection: MTL4ShaderReflection = [], prepared: Bool = false
    ) throws(RenderingError) -> any MTLRenderPipelineState {
        let key = try renderKey(
            vertexFunction: vertex, fragmentFunction: fragment, colorPixelFormats: colorPixelFormats, blendModes: blendModes, rasterSampleCount: rasterSampleCount, writeMasks: writeMasks,
            functionConstants: functionConstants, vertexConstants: vertexConstants, reflection: reflection)
        return try renderCache.value(for: key, named: key.label, prepared: prepared) { () throws(RenderingError) in
            try validateFunctionNames([vertex, fragment])
            let descriptor = try Self.makeRenderPipelineDescriptor(key, library: library)
            let options = Self.makeTaskOptions(archives: lookupArchives.withLock { $0 })
            return try RenderingError.bridging(as: { .pipelineCompilationFailed(key.label, $0) }) {
                try (archivingCompiler ?? compiler).makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: options)
            }
        }
    }

    package nonisolated func directRenderPipeline(
        vertex: String, fragment: String, format: MTLPixelFormat, blend: PipelineBlendMode, vertexConstants: FunctionConstants, reflection: MTL4ShaderReflection = [], prepared: Bool = false
    ) throws(RenderingError) -> any MTLRenderPipelineState {
        try directRenderPipeline(vertex: vertex, fragment: fragment, colorPixelFormats: [format], blendModes: [blend], vertexConstants: vertexConstants, reflection: reflection, prepared: prepared)
    }

    public func vectorRenderPipeline(
        colorPixelFormats: [MTLPixelFormat], rasterSampleCount: Int = 1, coverage: VectorCoverage = .init(), unspecialized: Bool = false, reflection: MTL4ShaderReflection = []
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        try await renderPipeline(
            vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: colorPixelFormats, rasterSampleCount: rasterSampleCount,
            functionConstants: coverage.functionConstants, vertexConstants: [:], unspecialized: unspecialized, reflection: reflection)
    }

    public func specializeRenderPipeline(_ basePipeline: any MTLRenderPipelineState, descriptor: sending MTL4RenderPipelineDescriptor) async throws(RenderingError) -> any MTLRenderPipelineState {
        let label = descriptor.label ?? "SpecializedRenderPipeline"
        try RenderingError.require(basePipeline.device === device, .sameDevice)
        descriptor.options = descriptor.options ?? MTL4PipelineOptions(reflection: [])
        let key = SpecializationKey(basePipeline: basePipeline, descriptor: descriptor)
        let activeCompiler = archivingCompiler ?? compiler
        return try await specializedRenderCache.value(for: key) { Self.startSpecializedRenderTask(compiler: activeCompiler, basePipeline: basePipeline, descriptor: descriptor, label: label) }.pipeline
    }

    private nonisolated func renderKey(
        vertexFunction: String, fragmentFunction: String, colorPixelFormats: [MTLPixelFormat], blendModes: [PipelineBlendMode], rasterSampleCount: Int, writeMasks: [MTLColorWriteMask],
        functionConstants: FunctionConstants?, vertexConstants: FunctionConstants?, reflection: MTL4ShaderReflection, unspecialized: Bool = false, supportIndirectCommandBuffers: Bool = false,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState = .identity
    ) throws(RenderingError) -> RenderPipelineKey {
        switch (colorPixelFormats.count, rasterSampleCount) {
        case (0...maximumColorAttachmentCount, 1...) where device.supportsTextureSampleCount(rasterSampleCount): ()
        case (0...maximumColorAttachmentCount, _): throw .unmet(.sampleCount(rasterSampleCount))
        default: throw .unmet(.capacity(colorPixelFormats.count, limit: maximumColorAttachmentCount))
        }
        let defaultWriteMask: MTLColorWriteMask = unspecialized ? .unspecialized : .all
        let attachments = colorPixelFormats.enumerated().map { index, pixelFormat in
            RenderColorAttachment(
                pixelFormat: unspecialized ? .unspecialized : pixelFormat, blendMode: unspecialized ? .unspecialized : (index < blendModes.count ? blendModes[index] : .disabled),
                writeMaskRawValue: (index < writeMasks.count ? writeMasks[index] : defaultWriteMask).rawValue)
        }
        return RenderPipelineKey(
            vertexFunction: vertexFunction, fragmentFunction: fragmentFunction, attachments: attachments, rasterSampleCount: rasterSampleCount,
            vertexConstants: try Self.validatedConstants(vertexConstants ?? functionConstants), fragmentConstants: try Self.validatedConstants(functionConstants),
            supportIndirectCommandBuffers: supportIndirectCommandBuffers, colorAttachmentMappingState: colorAttachmentMappingState, reflectionRawValue: reflection.rawValue)
    }

    private nonisolated static func compileRenderPipeline(
        _ key: RenderPipelineKey, library: any MTLLibrary, compiler: any MTL4Compiler, archives: [any MTL4Archive]
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        try await compileRender(makeRenderPipelineDescriptor(key, library: library), label: key.label, compiler: compiler, archives: archives)
    }

    private nonisolated static func makeRenderPipelineDescriptor(_ key: RenderPipelineKey, library: any MTLLibrary) throws(RenderingError) -> sending MTL4RenderPipelineDescriptor {
        let descriptor = MTL4RenderPipelineDescriptor()
        descriptor.label = key.label
        descriptor.vertexFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.vertexFunction, constantValues: key.vertexConstants)
        descriptor.fragmentFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.fragmentFunction, constantValues: key.fragmentConstants)
        descriptor.rasterSampleCount = key.rasterSampleCount
        descriptor.supportIndirectCommandBuffers = key.supportIndirectCommandBuffers ? .enabled : .disabled
        descriptor.colorAttachmentMappingState = key.colorAttachmentMappingState
        descriptor.options = MTL4PipelineOptions(reflection: MTL4ShaderReflection(rawValue: key.reflectionRawValue))

        let attachments = try key.attachments.indices.map { index throws(RenderingError) in
            switch descriptor.colorAttachments[index] {
            case let attachment?: attachment
            case nil: throw .unmet(.capacity(index + 1, limit: maximumColorAttachmentCount))
            }
        }
        zip(attachments, key.attachments).forEach { attachment, configuration in
            attachment.pixelFormat = configuration.pixelFormat
            configuration.blendMode.apply(to: attachment)
            attachment.writeMask = MTLColorWriteMask(rawValue: configuration.writeMaskRawValue)
        }
        return descriptor
    }

    private nonisolated static func compileRender(
        _ descriptor: sending MTL4PipelineDescriptor, label: String, compiler: any MTL4Compiler, archives: [any MTL4Archive]
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        let options = makeTaskOptions(archives: archives)
        do {
            return switch compiler.pipelineDataSetSerializer {
            case nil: try await compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: options)
            case .some: try autoreleasepool { try compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: options) }
            }
        } catch { throw .pipelineCompilationFailed(label, error as NSError) }
    }

    private nonisolated static func startSpecializedRenderTask(
        compiler: any MTL4Compiler, basePipeline: any MTLRenderPipelineState, descriptor: sending MTL4RenderPipelineDescriptor, label: String
    ) -> Task<Result<(base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState), RenderingError>, Never> {
        Task {
            do {
                let pipeline =
                    switch compiler.pipelineDataSetSerializer {
                    case nil: try await compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: basePipeline)
                    case .some: try autoreleasepool { try compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: basePipeline) }
                    }
                return .success((basePipeline, pipeline))
            } catch { return .failure(.pipelineCompilationFailed(label, error as NSError)) }
        }
    }

    // --- [MACHINE_LEARNING]

    public func machineLearningPipeline(
        functionName: String = "main", inputDimensions: [Int: [Int]] = [:], reflection: MTL4ShaderReflection = [.bindingInfo]
    ) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        try validateFunctionNames(CollectionOfOne(functionName))
        let key = MachineLearningPipelineKey(functionName: functionName, inputDimensions: inputDimensions, reflectionRawValue: reflection.rawValue)
        let activeCompiler = archivingCompiler ?? compiler
        return try await mlCache.value(for: key) { [library] in
            Self.launch { () async throws(RenderingError) in try await Self.compileMachineLearningPipeline(key, library: library, compiler: activeCompiler) }
        }
    }

    private nonisolated static func compileMachineLearningPipeline(
        _ key: MachineLearningPipelineKey, library: any MTLLibrary, compiler: any MTL4Compiler
    ) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        let descriptor = MTL4MachineLearningPipelineDescriptor()
        descriptor.label = key.functionName
        descriptor.machineLearningFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.functionName, constantValues: nil)
        descriptor.options = MTL4PipelineOptions(reflection: MTL4ShaderReflection(rawValue: key.reflectionRawValue))
        let inputExtents = try key.inputDimensions.map { bufferIndex, dimensions throws(RenderingError) -> (Int, MTLTensorExtents) in
            switch bufferIndex >= 0 && dimensions.allSatisfy({ $0 > 0 }) ? MTLTensorExtents(dimensions) : nil {
            case let extents?: (bufferIndex, extents)
            case nil: throw .unmet(.argument(.buffer(bufferIndex)))
            }
        }
        inputExtents.forEach { bufferIndex, extents in descriptor.setInputDimensions(extents, bufferIndex: bufferIndex) }
        do { return try await compiler.makeMachineLearningPipelineState(descriptor: descriptor) } catch { throw .pipelineCompilationFailed(key.functionName, error as NSError) }
    }

    // --- [COMPILATION]

    private nonisolated static func launch<Value: Sendable>(_ compile: @escaping @Sendable () async throws(RenderingError) -> Value) -> Task<Result<Value, RenderingError>, Never> {
        Task { await Result(catching: compile) }
    }

    private nonisolated func validateFunctionNames(_ names: some Sequence<String>) throws(RenderingError) {
        switch names.first(where: { !functionNames.contains($0) }) {
        case let missing?: throw .functionNotFound([missing])
        case nil: ()
        }
    }

    private static func validatedConstants(_ values: FunctionConstants?) throws(RenderingError) -> FunctionConstants? {
        switch values?.values.keys.lazy.filter({ $0 < 0 }).min() {
        case let invalid?: throw .unmet(.functionConstant(invalid))
        case nil: return values.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    private static func makeFunctionDescriptor(library: any MTLLibrary, name: String, constantValues: FunctionConstants?) -> MTL4FunctionDescriptor {
        let base = MTL4LibraryFunctionDescriptor()
        base.library = library
        base.name = name
        switch constantValues ?? (library.makeFunction(name: name)?.functionConstantsDictionary.isEmpty == false ? FunctionConstants() : nil) {
        case nil: return base
        case let constants?:
            let specialized = MTL4SpecializedFunctionDescriptor()
            specialized.functionDescriptor = base
            specialized.constantValues = constants.makeMTLFunctionConstantValues()
            return specialized
        }
    }

    private static func makeTaskOptions(archives: [any MTL4Archive]) -> MTL4CompilerTaskOptions? {
        switch archives.count {
        case 0: return nil
        default:
            let options = MTL4CompilerTaskOptions()
            options.lookupArchives = archives
            return options
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTL4PipelineOptions {
    package convenience init(reflection: MTL4ShaderReflection) {
        self.init()
        shaderReflection = reflection
        shaderValidation = .enabled
    }
}
