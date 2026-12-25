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

private struct SpecializationKey: Hashable {
    let request: RenderRequest
    let base: ObjectIdentifier
}

private struct MachineLearningPipelineKey: Hashable {
    let functionName: String
    let inputDimensions: [Int: [Int]]
    let reflectionRawValue: UInt
}

public actor PipelineLibrary {
    public static let bindingReflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]

    public nonisolated let device: any MTLDevice
    public nonisolated let library: any MTLLibrary
    private nonisolated let functionNames: Set<String>
    private nonisolated let compiler: any MTL4Compiler
    private let serializer: (any MTL4PipelineDataSetSerializer)?
    private nonisolated let lookupArchives: Mutex<[any MTL4Archive]>
    private nonisolated let computeCache = PipelineCache<ComputeRequest, any MTLComputePipelineState>()
    private nonisolated let renderCache = PipelineCache<RenderRequest, any MTLRenderPipelineState>()
    private nonisolated let specializedCache = PipelineCache<SpecializationKey, (base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState)>()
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
        self.compiler =
            switch archivePair {
            case let archive?: archive.compiler
            case nil: try device.sharedCompiler()
            }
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
        let computed = computeCache.keys.flatMap { [$0.function] + $0.linkage.functions }
        let rendered = renderCache.keys.flatMap(\.functions)
        return functionNames.subtracting(computed).subtracting(rendered)
    }

    // --- [ARCHIVES]

    nonisolated var hasPipelines: Bool { computeCache.keys.contains { $0.function != TimestampPrimer.functionName } || !renderCache.keys.isEmpty }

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

    public func pipeline(for request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let request = try validated(request)
        return try await computeCache.value(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    public nonisolated func ready(_ request: ComputeRequest) throws(RenderingError) -> (any MTLComputePipelineState)? {
        let request = try validated(request)
        return try computeCache.ready(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    package nonisolated func prepared(_ request: ComputeRequest) throws(RenderingError) -> any MTLComputePipelineState {
        switch try ready(request) {
        case let pipeline?: pipeline
        case nil: throw .unmet(.preparedPipeline(request.function))
        }
    }

<<<<<<< rebuild
    private nonisolated func validated(_ request: ComputeRequest) throws(RenderingError) -> ComputeRequest {
        try validateFunctionNames(chain(CollectionOfOne(request.function), request.linkage.functions))
        try Self.validate(request.constants)
        var request = request
        request.linkage =
            switch request.linkage {
            case .binaryFunctions(let names) where device.isCaptured: .staticFunctions(names)
            case let linkage: linkage
            }
        return request
||||||| base
    public func vectorComputePipeline(coverage: VectorCoverage = .init(), reflection: MTL4ShaderReflection = []) async throws(RenderingError) -> any MTLComputePipelineState {
        try await computePipeline(functionName: "vector_resolve_compute", constantValues: coverage.functionConstants, reflection: reflection)
=======
    public func vectorComputePipeline(reflection: MTL4ShaderReflection = []) async throws(RenderingError) -> any MTLComputePipelineState {
        try await computePipeline(functionName: "vector_resolve_compute", reflection: reflection)
>>>>>>> shaders
    }

    public func stitchedComputePipeline(
        graph: sending MTLFunctionStitchingGraph, functions: [String], linkedTo function: String? = nil, label: String? = nil, supportIndirectCommandBuffers: Bool = false,
        reflection: MTL4ShaderReflection = []
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        try validateFunctionNames(chain(functions, CollectionOfOne(function).lazy.compactMap(\.self)))
        let resolvedLabel = label ?? function ?? graph.functionName
        let stitched = MTL4StitchedFunctionDescriptor()
        stitched.functionGraph = graph
        stitched.functionDescriptors = functions.map { name in Self.makeFunctionDescriptor(library: library, name: name, constants: [:]) }
        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.label = resolvedLabel
        switch function {
        case let base?:
            pipelineDescriptor.computeFunctionDescriptor = Self.makeFunctionDescriptor(library: library, name: base, constants: [:])
            let linkage = MTL4StaticLinkingDescriptor()
            linkage.functionDescriptors = [stitched]
            pipelineDescriptor.staticLinkingDescriptor = linkage
        case nil: pipelineDescriptor.computeFunctionDescriptor = stitched
        }
        pipelineDescriptor.supportIndirectCommandBuffers = supportIndirectCommandBuffers ? .enabled : .disabled
        pipelineDescriptor.options = MTL4PipelineOptions(reflection: reflection)
        let taskOptions = Self.makeTaskOptions(archives: lookupArchives.withLock { $0 })
        return try await Self.compileCompute(compiler: compiler, descriptor: pipelineDescriptor, taskOptions: taskOptions, label: resolvedLabel)
    }

    public func makeTimestampPrimer() async throws(RenderingError) -> TimestampPrimer {
        let pipeline = try await pipeline(for: ComputeRequest(TimestampPrimer.functionName, reflects: false))
        return TimestampPrimer(pipeline: pipeline)
    }

    private nonisolated func compile(_ request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let compiler = try request.function == TimestampPrimer.functionName ? device.sharedCompiler() : compiler
        let archives = lookupArchives.withLock { $0 }
        let descriptor = Self.makeDescriptor(request, library: library)
        let dynamicLinking: MTL4PipelineStageDynamicLinkingDescriptor?
        switch request.linkage {
        case .unlinked: dynamicLinking = nil
        case .staticFunctions(let functions):
            let staticLinking = MTL4StaticLinkingDescriptor()
            staticLinking.functionDescriptors = functions.map { Self.makeFunctionDescriptor(library: library, name: $0, constants: [:]) }
            descriptor.staticLinkingDescriptor = staticLinking
            dynamicLinking = nil
        case .binaryFunctions(let functions):
            descriptor.supportBinaryLinking = true
            dynamicLinking = try await Self.makeDynamicLinkingDescriptor(functionNames: functions, library: library, compiler: compiler, lookupArchives: archives)
        }
        return try await Self.compileCompute(compiler: compiler, descriptor: descriptor, taskOptions: Self.makeTaskOptions(archives: archives), label: request.function, dynamicLinking: dynamicLinking)
    }

    private nonisolated static func makeDescriptor(_ request: ComputeRequest, library: any MTLLibrary) -> sending MTL4ComputePipelineDescriptor {
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.label = request.function
        descriptor.computeFunctionDescriptor = makeFunctionDescriptor(library: library, name: request.function, constants: request.constants)
        descriptor.supportIndirectCommandBuffers = request.supportsIndirectCommands ? .enabled : .disabled
        descriptor.options = MTL4PipelineOptions(reflection: request.reflects ? bindingReflection : [])
        return descriptor
    }

    private static func makeDynamicLinkingDescriptor(
        functionNames: [String], library: any MTLLibrary, compiler: any MTL4Compiler, lookupArchives: [any MTL4Archive]
    ) async throws(RenderingError) -> sending MTL4PipelineStageDynamicLinkingDescriptor {
        let binaryFunctions = try await functionNames.concurrentMap(maxConcurrent: 1) { functionName async throws(RenderingError) -> any MTL4BinaryFunction in
            let descriptor = MTL4BinaryFunctionDescriptor()
            descriptor.name = functionName
            descriptor.functionDescriptor = makeFunctionDescriptor(library: library, name: functionName, constants: [:])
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

    public func pipeline(for request: RenderRequest, specializing base: (any MTLRenderPipelineState)? = nil) async throws(RenderingError) -> any MTLRenderPipelineState {
        let request = try validated(request)
        switch base {
        case nil: return try await renderCache.value(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
        case let base?:
            try RenderingError.require(base.device === device, .sameDevice)
            let key = SpecializationKey(request: request, base: ObjectIdentifier(base))
            return try await specializedCache.value(for: key) { [self] () async throws(RenderingError) in (base, try await specialize(base, to: request)) }.pipeline
        }
    }

    public nonisolated func ready(_ request: RenderRequest) throws(RenderingError) -> (any MTLRenderPipelineState)? {
        let request = try validated(request)
        return try renderCache.ready(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    package nonisolated func prepared(_ request: RenderRequest) throws(RenderingError) -> any MTLRenderPipelineState {
        switch try ready(request) {
        case let pipeline?: pipeline
        case nil: throw .unmet(.preparedPipeline(request.label))
        }
    }

    private nonisolated func validated(_ request: RenderRequest) throws(RenderingError) -> RenderRequest {
        try validateFunctionNames(request.functions)
        try Self.validate(request.constants)
        _ = try request.geometryConstants.map(Self.validate)
        try RenderingError.require(request.attachments.count <= maximumColorAttachmentCount, .capacity(request.attachments.count, limit: maximumColorAttachmentCount))
        try RenderingError.require(request.sampleCount > 0 && device.supportsTextureSampleCount(request.sampleCount), .sampleCount(request.sampleCount))
        return request
    }

<<<<<<< rebuild
    private nonisolated func compile(_ request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState {
        try await Self.compileRender(Self.makeDescriptor(request, library: library), label: request.label, compiler: compiler, archives: lookupArchives.withLock { $0 })
||||||| base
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
        case (0...maximumColorAttachmentCount, _): throw .init(.unmet(.sampleCount(rasterSampleCount)))
        default: throw .init(.unmet(.capacity(colorPixelFormats.count, limit: maximumColorAttachmentCount)))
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
=======
    public func vectorRenderPipeline(
        colorPixelFormats: [MTLPixelFormat], rasterSampleCount: Int = 1, unspecialized: Bool = false, reflection: MTL4ShaderReflection = []
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        try await renderPipeline(
            vertexFunction: "vector_quad_vertex", fragmentFunction: "vector_resolve_fragment", colorPixelFormats: colorPixelFormats, rasterSampleCount: rasterSampleCount,
            functionConstants: [:], vertexConstants: [:], unspecialized: unspecialized, reflection: reflection)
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
        case (0...maximumColorAttachmentCount, _): throw .init(.unmet(.sampleCount(rasterSampleCount)))
        default: throw .init(.unmet(.capacity(colorPixelFormats.count, limit: maximumColorAttachmentCount)))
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
>>>>>>> shaders
    }

    private nonisolated func specialize(_ base: any MTLRenderPipelineState, to request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState {
        let descriptor = Self.makeDescriptor(request, library: library)
        do {
            return switch compiler.pipelineDataSetSerializer {
            case nil: try await compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base)
            case .some: try autoreleasepool { try compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base) }
            }
        } catch { throw .pipelineCompilationFailed(request.label, error as NSError) }
    }

    public func renderPipeline(
        descriptor: sending MTL4PipelineDescriptor, label: String, reflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        descriptor.label = descriptor.label ?? label
        let options = descriptor.options ?? MTL4PipelineOptions(reflection: [])
        options.shaderReflection.formUnion(reflection)
        descriptor.options = options
        return try await Self.compileRender(descriptor, label: label, compiler: compiler, archives: lookupArchives.withLock { $0 })
    }

    private nonisolated static func makeDescriptor(_ request: RenderRequest, library: any MTLLibrary) -> sending MTL4PipelineDescriptor {
        func function(_ name: String, _ constants: FunctionConstants) -> MTL4FunctionDescriptor { makeFunctionDescriptor(library: library, name: name, constants: constants) }
        func fill(_ attachments: MTL4RenderPipelineColorAttachmentDescriptorArray) {
            request.attachments.enumerated().forEach { index, stated in
                attachments[index]?.pixelFormat = stated.format
                attachments[index]?.writeMask = stated.writeMask
                attachments[index].map(stated.blend.apply)
            }
        }
        let geometry = request.geometryConstants ?? request.constants
        let fragment = request.fragment.map { function($0, request.constants) }
        let pipeline: MTL4PipelineDescriptor
        switch request.stages {
        case .vertex(let name):
            let descriptor = MTL4RenderPipelineDescriptor()
            descriptor.vertexFunctionDescriptor = function(name, geometry)
            descriptor.fragmentFunctionDescriptor = fragment
            descriptor.rasterSampleCount = request.sampleCount
            descriptor.inputPrimitiveTopology = request.topology
            descriptor.maxVertexAmplificationCount = request.amplification
            descriptor.alphaToCoverageState = request.coversByAlpha ? .enabled : .disabled
            descriptor.alphaToOneState = request.writesOpaqueAlpha ? .enabled : .disabled
            descriptor.isRasterizationEnabled = request.isRasterized
            descriptor.colorAttachmentMappingState = request.mapsAttachments ? .inherited : .identity
            descriptor.supportIndirectCommandBuffers = request.supportsIndirectCommands ? .enabled : .disabled
            fill(descriptor.colorAttachments)
            pipeline = descriptor
        case .mesh(let name, let object):
            let descriptor = MTL4MeshRenderPipelineDescriptor()
            descriptor.meshFunctionDescriptor = function(name, geometry)
            descriptor.objectFunctionDescriptor = object.map { function($0, geometry) }
            descriptor.fragmentFunctionDescriptor = fragment
            descriptor.rasterSampleCount = request.sampleCount
            descriptor.maxVertexAmplificationCount = request.amplification
            descriptor.alphaToCoverageState = request.coversByAlpha ? .enabled : .disabled
            descriptor.alphaToOneState = request.writesOpaqueAlpha ? .enabled : .disabled
            descriptor.isRasterizationEnabled = request.isRasterized
            descriptor.colorAttachmentMappingState = request.mapsAttachments ? .inherited : .identity
            descriptor.supportIndirectCommandBuffers = request.supportsIndirectCommands ? .enabled : .disabled
            fill(descriptor.colorAttachments)
            pipeline = descriptor
        case .tile(let name):
            let descriptor = MTL4TileRenderPipelineDescriptor()
            descriptor.tileFunctionDescriptor = function(name, request.constants)
            descriptor.rasterSampleCount = request.sampleCount
            request.attachments.enumerated().forEach { index, stated in descriptor.colorAttachments[index].pixelFormat = stated.format }
            pipeline = descriptor
        }
        pipeline.label = request.label
        pipeline.options = MTL4PipelineOptions(reflection: request.reflects ? bindingReflection : [])
        return pipeline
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

    // --- [MACHINE_LEARNING]

    public func machineLearningPipeline(
        functionName: String = "main", inputDimensions: [Int: [Int]] = [:], reflection: MTL4ShaderReflection = [.bindingInfo]
    ) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        try validateFunctionNames(CollectionOfOne(functionName))
        let key = MachineLearningPipelineKey(functionName: functionName, inputDimensions: inputDimensions, reflectionRawValue: reflection.rawValue)
        return try await mlCache.value(for: key) { [library, compiler] () async throws(RenderingError) in try await Self.compileMachineLearningPipeline(key, library: library, compiler: compiler) }
    }

    private nonisolated static func compileMachineLearningPipeline(
        _ key: MachineLearningPipelineKey, library: any MTLLibrary, compiler: any MTL4Compiler
    ) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        let descriptor = MTL4MachineLearningPipelineDescriptor()
        descriptor.label = key.functionName
        descriptor.machineLearningFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.functionName, constants: [:])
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

    private nonisolated func validateFunctionNames(_ names: some Sequence<String>) throws(RenderingError) {
        switch names.first(where: { !functionNames.contains($0) }) {
        case let missing?: throw .functionNotFound([missing])
        case nil: ()
        }
    }

    private static func validate(_ constants: FunctionConstants) throws(RenderingError) {
        switch constants.values.keys.lazy.filter({ $0 < 0 }).min() {
        case let invalid?: throw .unmet(.functionConstant(invalid))
        case nil: ()
        }
    }

    private static func makeFunctionDescriptor(library: any MTLLibrary, name: String, constants: FunctionConstants) -> MTL4FunctionDescriptor {
        let base = MTL4LibraryFunctionDescriptor()
        base.library = library
        base.name = name
        return switch constants.isEmpty && library.makeFunction(name: name)?.functionConstantsDictionary.isEmpty != false {
        case true: base
        case false: specialize(base, constants: constants)
        }
    }

    private static func specialize(_ function: MTL4LibraryFunctionDescriptor, constants: FunctionConstants) -> MTL4FunctionDescriptor {
        let specialized = MTL4SpecializedFunctionDescriptor()
        specialized.functionDescriptor = function
        specialized.constantValues = constants.makeMTLFunctionConstantValues()
        return specialized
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
