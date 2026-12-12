internal import Algorithms
public import Encoding
public import Foundation
@unsafe @preconcurrency public import Metal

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

// --- [MODELS] --------------------------------------------------------------------------

private let maximumColorAttachmentCount = 8

public struct FunctionConstants: Hashable, Sendable, ExpressibleByDictionaryLiteral {
    public private(set) var values: [Int: FunctionConstantValue]

    public var isEmpty: Bool { values.isEmpty }

    public init(_ values: [Int: FunctionConstantValue] = [:]) { self.values = values }

    public init(dictionaryLiteral elements: (Int, FunctionConstantValue)...) { self.values = Dictionary(elements, uniquingKeysWith: { _, latest in latest }) }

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

private enum ComputeLinkage: Hashable {
    case unlinked
    case staticFunctions([String])
    case binaryFunctions([String])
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
    let constants: FunctionConstants?
    let supportIndirectCommandBuffers: Bool
    let colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState
    let reflectionRawValue: UInt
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

private enum PipelineCacheEntry<Value: Sendable> {
    case compiling(Task<Result<Value, DomainError<MetalPipelineReason>>, Never>)
    case ready(Value)
}

private struct PipelineCache<Key: Hashable, Value: Sendable> {
    private var entries: [Key: PipelineCacheEntry<Value>] = [:]

    mutating func entry(for key: Key, start: () -> Task<Result<Value, DomainError<MetalPipelineReason>>, Never>) -> PipelineCacheEntry<Value> {
        switch entries[key] {
        case let entry?: return entry
        case nil:
            let entry = PipelineCacheEntry.compiling(start())
            entries[key] = entry
            return entry
        }
    }

    mutating func complete(_ task: Task<Result<Value, DomainError<MetalPipelineReason>>, Never>, for key: Key, with outcome: Result<Value, DomainError<MetalPipelineReason>>) {
        switch entries[key] {
        case .compiling(let current) where current == task: entries[key] = try? .ready(outcome.get())
        default: break
        }
    }
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor PipelineLibrary {
    // --- [STATE]

    public nonisolated let device: any MTLDevice
    public nonisolated let library: any MTLLibrary
    private nonisolated let functionNames: Set<String>
    private let compiler: any MTL4Compiler
    private let archivingCompiler: (any MTL4Compiler)?
    private let serializer: (any MTL4PipelineDataSetSerializer)?
    private var lookupArchives: [any MTL4Archive]
    private var computeCache = PipelineCache<ComputePipelineKey, any MTLComputePipelineState>()
    private var renderCache = PipelineCache<RenderPipelineKey, any MTLRenderPipelineState>()
    private var specializedRenderCache = PipelineCache<SpecializationKey, (base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState)>()
    private var mlCache = PipelineCache<MachineLearningPipelineKey, any MTL4MachineLearningPipelineState>()

    public static func loadEffectsLibrary(device: any MTLDevice, bundle: Bundle? = nil) throws(DomainError<MetalPipelineReason>) -> any MTLLibrary {
        let resources = bundle ?? .module
        return try DomainError<MetalPipelineReason>.catching(subject: resources.bundleURL.lastPathComponent, as: { (error: any Error) in .libraryNotFound(error.localizedDescription) }) {
            try device.makeDefaultLibrary(bundle: resources)
        }
    }

    public init(device: any MTLDevice, library: (any MTLLibrary)? = nil, captureBinariesForArchive: Bool = false, lookupArchives: [any MTL4Archive] = []) throws(DomainError<MetalPipelineReason>) {
        guard device.supportsFamily(.metal4) else { throw .init(subject: "PipelineLibrary", reason: .metal4Unsupported) }
        let resolvedLibrary: any MTLLibrary =
            switch library {
            case .some(let provided): provided
            case .none: try Self.loadEffectsLibrary(device: device)
            }
        guard resolvedLibrary.device === device else { throw .init(subject: "PipelineLibrary", reason: .invalidPassUsage("The library and compiler require the same Metal device")) }
        let compilerDescriptor = MTL4CompilerDescriptor()
        compilerDescriptor.label = "MetalPipeline.Compiler"
        let compiler = try DomainError<MetalPipelineReason>.catching(subject: "MTL4Compiler", as: { (error: any Error) in .resourceCreationFailed(error.localizedDescription) }) {
            try device.makeCompiler(descriptor: compilerDescriptor)
        }
        let archivePair: (compiler: any MTL4Compiler, serializer: any MTL4PipelineDataSetSerializer)? =
            switch captureBinariesForArchive {
            case false: nil
            case true:
                try DomainError<MetalPipelineReason>.catching(subject: "MTL4Compiler.Archive", as: { (error: any Error) in .resourceCreationFailed(error.localizedDescription) }) {
                    let serializerDescriptor = MTL4PipelineDataSetSerializerDescriptor()
                    serializerDescriptor.configuration = .captureBinaries
                    let createdSerializer = device.makePipelineDataSetSerializer(descriptor: serializerDescriptor)
                    let archiveDescriptor = MTL4CompilerDescriptor()
                    archiveDescriptor.label = "MetalPipeline.ArchivingCompiler"
                    archiveDescriptor.pipelineDataSetSerializer = createdSerializer
                    return (try device.makeCompiler(descriptor: archiveDescriptor), createdSerializer)
                }
            }
        self.device = device
        self.library = resolvedLibrary
        self.functionNames = Set(resolvedLibrary.functionNames)
        self.compiler = compiler
        self.archivingCompiler = archivePair?.compiler
        self.serializer = archivePair?.serializer
        self.lookupArchives = lookupArchives
    }

    // --- [ARCHIVES]

    public func loadArchive(at url: URL) throws(DomainError<MetalPipelineReason>) {
        let archive = try DomainError<MetalPipelineReason>.catching(subject: url.lastPathComponent, as: { (error: any Error) in .archiveSerializationFailed(url.lastPathComponent, error as NSError) })
        { try device.makeArchive(url: url) }
        lookupArchives.append(archive)
    }

    public func serializeArchive(to url: URL) throws(DomainError<MetalPipelineReason>) {
        guard let serializer else { throw .init(subject: url.lastPathComponent, reason: .resourceCreationFailed("MTL4PipelineDataSetSerializer not enabled")) }
        try DomainError<MetalPipelineReason>.catching(subject: url.lastPathComponent, as: { (error: any Error) in .archiveSerializationFailed(url.lastPathComponent, error as NSError) }) {
            try serializer.serializeAsArchiveAndFlush(url: url)
        }
    }

    // --- [PIPELINES]

    public func computePipeline(
        functionName: String, constantValues: FunctionConstants? = nil, binaryLinkedFunctions: [String] = [], supportIndirectCommandBuffers: Bool = false, reflection: MTL4ShaderReflection = []
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLComputePipelineState {
        try validateFunctionNames(chain(CollectionOfOne(functionName), binaryLinkedFunctions))
        let linkage: ComputeLinkage =
            switch binaryLinkedFunctions.count {
            case 0: .unlinked
            default: GPUCapture.isCaptureDevice(device) ? .staticFunctions(binaryLinkedFunctions) : .binaryFunctions(binaryLinkedFunctions)
            }
        let key = ComputePipelineKey(
            functionName: functionName, linkage: linkage, supportIndirectCommandBuffers: supportIndirectCommandBuffers, reflectionRawValue: reflection.rawValue,
            constants: try Self.validatedConstants(constantValues, subject: functionName))
        let activeCompiler = functionName == TimestampPrimer.functionName ? compiler : (archivingCompiler ?? compiler)
        let entry = computeCache.entry(for: key) { [library, lookupArchives] in
            Self.launch { () async throws(DomainError<MetalPipelineReason>) in try await Self.compileComputePipeline(key, library: library, compiler: activeCompiler, archives: lookupArchives) }
        }
        switch entry {
        case .ready(let pipeline): return pipeline
        case .compiling(let task):
            let outcome = await task.value
            computeCache.complete(task, for: key, with: outcome)
            return try outcome.get()
        }
    }

    public func renderPipeline(
        vertexFunction: String, fragmentFunction: String, colorPixelFormats: [MTLPixelFormat], blendModes: [PipelineBlendMode] = [], rasterSampleCount: Int = 1, writeMasks: [MTLColorWriteMask] = [],
        functionConstants: FunctionConstants? = nil, unspecialized: Bool = false, supportIndirectCommandBuffers: Bool = false,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState = .identity, reflection: MTL4ShaderReflection = []
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState {
        try validateFunctionNames([vertexFunction, fragmentFunction])
        guard colorPixelFormats.count <= maximumColorAttachmentCount else {
            throw .init(subject: vertexFunction, reason: .invalidPassUsage("Render pipelines support at most eight color attachments"))
        }
        guard rasterSampleCount > 0, device.supportsTextureSampleCount(rasterSampleCount) else {
            throw .init(subject: vertexFunction, reason: .invalidPassUsage("Unsupported raster sample count \(rasterSampleCount)"))
        }
        let attachments = colorPixelFormats.enumerated().map { index, pixelFormat in
            RenderColorAttachment(
                pixelFormat: unspecialized ? .invalid : pixelFormat, blendMode: unspecialized ? .unspecialized : (index < blendModes.count ? blendModes[index] : .disabled),
                writeMaskRawValue: (index < writeMasks.count ? writeMasks[index] : .all).rawValue)
        }
        let key = RenderPipelineKey(
            vertexFunction: vertexFunction, fragmentFunction: fragmentFunction, attachments: attachments, rasterSampleCount: rasterSampleCount,
            constants: try Self.validatedConstants(functionConstants, subject: vertexFunction), supportIndirectCommandBuffers: supportIndirectCommandBuffers,
            colorAttachmentMappingState: colorAttachmentMappingState, reflectionRawValue: reflection.rawValue)
        let activeCompiler = archivingCompiler ?? compiler
        let entry = renderCache.entry(for: key) { [library, lookupArchives] in
            Self.launch { () async throws(DomainError<MetalPipelineReason>) in try await Self.compileRenderPipeline(key, library: library, compiler: activeCompiler, archives: lookupArchives) }
        }
        switch entry {
        case .ready(let pipeline): return pipeline
        case .compiling(let task):
            let outcome = await task.value
            renderCache.complete(task, for: key, with: outcome)
            return try outcome.get()
        }
    }

    public func renderPipeline(
        descriptor: sending MTL4PipelineDescriptor, label: String, reflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState {
        descriptor.label = descriptor.label ?? label
        let options = descriptor.options ?? MTL4PipelineOptions()
        options.shaderReflection.formUnion(reflection)
        descriptor.options = options
        return try await Self.compileRender(descriptor, label: label, compiler: archivingCompiler ?? compiler, archives: lookupArchives)
    }

    public func specializeRenderPipeline(
        _ basePipeline: any MTLRenderPipelineState, descriptor: sending MTL4RenderPipelineDescriptor
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState {
        let key = SpecializationKey(basePipeline: basePipeline, descriptor: descriptor)
        let label = descriptor.label ?? "SpecializedRenderPipeline"
        let activeCompiler = archivingCompiler ?? compiler
        let entry = specializedRenderCache.entry(for: key) { Self.startSpecializedRenderTask(compiler: activeCompiler, basePipeline: basePipeline, descriptor: descriptor, label: label) }
        switch entry {
        case .ready(let specialized): return specialized.pipeline
        case .compiling(let task):
            let outcome = await task.value
            specializedRenderCache.complete(task, for: key, with: outcome)
            return try outcome.get().pipeline
        }
    }

    public func stitchedComputePipeline(
        graph: sending MTLFunctionStitchingGraph, functions: [String], linkedTo function: String? = nil, label: String? = nil, supportIndirectCommandBuffers: Bool = false,
        reflection: MTL4ShaderReflection = []
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLComputePipelineState {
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
        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection
        pipelineDescriptor.options = options
        let activeCompiler = archivingCompiler ?? compiler
        let taskOptions = Self.makeTaskOptions(archives: lookupArchives)
        return try await Self.compileCompute(compiler: activeCompiler, descriptor: pipelineDescriptor, taskOptions: taskOptions, label: resolvedLabel)
    }

    public func machineLearningPipeline(
        functionName: String = "main", inputDimensions: [Int: [Int]] = [:], reflection: MTL4ShaderReflection = [.bindingInfo]
    ) async throws(DomainError<MetalPipelineReason>) -> any MTL4MachineLearningPipelineState {
        try validateFunctionNames(CollectionOfOne(functionName))
        let key = MachineLearningPipelineKey(functionName: functionName, inputDimensions: inputDimensions, reflectionRawValue: reflection.rawValue)
        let activeCompiler = archivingCompiler ?? compiler
        let entry = mlCache.entry(for: key) { [library] in
            Self.launch { () async throws(DomainError<MetalPipelineReason>) in try await Self.compileMachineLearningPipeline(key, library: library, compiler: activeCompiler) }
        }
        switch entry {
        case .ready(let pipeline): return pipeline
        case .compiling(let task):
            let outcome = await task.value
            mlCache.complete(task, for: key, with: outcome)
            return try outcome.get()
        }
    }

    public func reflectComputeBindings(functionName: String) async throws(DomainError<MetalPipelineReason>) -> [any MTLBinding] {
        let pipeline = try await computePipeline(functionName: functionName, reflection: [.bindingInfo, .bufferTypeInfo])
        return pipeline.reflection?.bindings ?? []
    }

    public func makeTimestampPrimer() async throws(DomainError<MetalPipelineReason>) -> TimestampPrimer {
        let pipeline = try await computePipeline(functionName: TimestampPrimer.functionName)
        return TimestampPrimer(pipeline: pipeline)
    }

    // --- [COMPILATION]

    private nonisolated static func launch<Value: Sendable>(
        _ compile: @escaping @Sendable () async throws(DomainError<MetalPipelineReason>) -> Value
    ) -> Task<Result<Value, DomainError<MetalPipelineReason>>, Never> { Task { await Result(catching: compile) } }

    private nonisolated func validateFunctionNames(_ names: some Sequence<String>) throws(DomainError<MetalPipelineReason>) {
        switch names.first(where: { !functionNames.contains($0) }) {
        case let missing?: throw .init(subject: missing, reason: .functionNotFound(missing))
        case nil: break
        }
    }

    private static func validatedConstants(_ values: FunctionConstants?, subject: String) throws(DomainError<MetalPipelineReason>) -> FunctionConstants? {
        switch values?.values.keys.lazy.filter({ $0 < 0 }).min() {
        case let invalid?: throw .init(subject: subject, reason: .invalidPassUsage("Invalid function constant index \(invalid)"))
        case nil: return values.flatMap { $0.isEmpty ? nil : $0 }
        }
    }

    private nonisolated static func compileCompute(
        compiler: any MTL4Compiler, descriptor: sending MTL4ComputePipelineDescriptor, taskOptions: sending MTL4CompilerTaskOptions?, label: String,
        dynamicLinking: sending MTL4PipelineStageDynamicLinkingDescriptor? = nil
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLComputePipelineState {
        do { return try await compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: dynamicLinking, compilerTaskOptions: taskOptions) } catch {
            throw .init(subject: label, reason: .pipelineCompilationFailed(label, error as NSError))
        }
    }

    private nonisolated static func startSpecializedRenderTask(
        compiler: any MTL4Compiler, basePipeline: any MTLRenderPipelineState, descriptor: sending MTL4RenderPipelineDescriptor, label: String
    ) -> Task<Result<(base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState), DomainError<MetalPipelineReason>>, Never> {
        Task {
            do { return .success((basePipeline, try await compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: basePipeline))) } catch {
                return .failure(.init(subject: label, reason: .pipelineCompilationFailed(label, error as NSError)))
            }
        }
    }

    private nonisolated static func compileRender(
        _ descriptor: sending MTL4PipelineDescriptor, label: String, compiler: any MTL4Compiler, archives: [any MTL4Archive]
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState {
        do { return try await compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: makeTaskOptions(archives: archives)) } catch {
            throw .init(subject: label, reason: .pipelineCompilationFailed(label, error as NSError))
        }
    }

    private nonisolated static func compileComputePipeline(
        _ key: ComputePipelineKey, library: any MTLLibrary, compiler: any MTL4Compiler, archives: [any MTL4Archive]
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLComputePipelineState {
        let descriptor = MTL4ComputePipelineDescriptor()
        descriptor.label = key.functionName
        descriptor.computeFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.functionName, constantValues: key.constants)
        descriptor.supportIndirectCommandBuffers = key.supportIndirectCommandBuffers ? .enabled : .disabled
        let options = MTL4PipelineOptions()
        options.shaderReflection = MTL4ShaderReflection(rawValue: key.reflectionRawValue)
        descriptor.options = options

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

    private nonisolated static func compileRenderPipeline(
        _ key: RenderPipelineKey, library: any MTLLibrary, compiler: any MTL4Compiler, archives: [any MTL4Archive]
    ) async throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState {
        let descriptor = MTL4RenderPipelineDescriptor()
        let label = "\(key.vertexFunction)+\(key.fragmentFunction)"
        descriptor.label = label
        descriptor.vertexFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.vertexFunction, constantValues: key.constants)
        descriptor.fragmentFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.fragmentFunction, constantValues: key.constants)
        descriptor.rasterSampleCount = key.rasterSampleCount
        descriptor.supportIndirectCommandBuffers = key.supportIndirectCommandBuffers ? .enabled : .disabled
        descriptor.colorAttachmentMappingState = key.colorAttachmentMappingState
        let options = MTL4PipelineOptions()
        options.shaderReflection = MTL4ShaderReflection(rawValue: key.reflectionRawValue)
        descriptor.options = options

        for (index, configuration) in key.attachments.enumerated() {
            switch descriptor.colorAttachments[index] {
            case let attachment?:
                attachment.pixelFormat = configuration.pixelFormat
                configuration.blendMode.apply(to: attachment)
                attachment.writeMask = MTLColorWriteMask(rawValue: configuration.writeMaskRawValue)
            case nil: throw .init(subject: key.vertexFunction, reason: .invalidPassUsage("Color attachment index \(index) out of range"))
            }
        }

        return try await compileRender(descriptor, label: label, compiler: compiler, archives: archives)
    }

    private nonisolated static func compileMachineLearningPipeline(
        _ key: MachineLearningPipelineKey, library: any MTLLibrary, compiler: any MTL4Compiler
    ) async throws(DomainError<MetalPipelineReason>) -> any MTL4MachineLearningPipelineState {
        let descriptor = MTL4MachineLearningPipelineDescriptor()
        descriptor.label = key.functionName
        descriptor.machineLearningFunctionDescriptor = makeFunctionDescriptor(library: library, name: key.functionName, constantValues: nil)
        let options = MTL4PipelineOptions()
        options.shaderReflection = MTL4ShaderReflection(rawValue: key.reflectionRawValue)
        descriptor.options = options
        for (bufferIndex, dimensions) in key.inputDimensions {
            guard bufferIndex >= 0, dimensions.allSatisfy({ $0 > 0 }), let extents = MTLTensorExtents(dimensions) else {
                throw .init(subject: key.functionName, reason: .invalidPassUsage("Invalid tensor extents at buffer index \(bufferIndex)"))
            }
            descriptor.setInputDimensions(extents, bufferIndex: bufferIndex)
        }
        do { return try await compiler.makeMachineLearningPipelineState(descriptor: descriptor) } catch {
            throw .init(subject: key.functionName, reason: .pipelineCompilationFailed(key.functionName, error as NSError))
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

    private static func makeDynamicLinkingDescriptor(
        functionNames: [String], library: any MTLLibrary, compiler: any MTL4Compiler, lookupArchives: [any MTL4Archive]
    ) async throws(DomainError<MetalPipelineReason>) -> sending MTL4PipelineStageDynamicLinkingDescriptor {
        var binaryFunctions: [any MTL4BinaryFunction] = []
        binaryFunctions.reserveCapacity(functionNames.count)
        for functionName in functionNames {
            let descriptor = MTL4BinaryFunctionDescriptor()
            descriptor.name = functionName
            descriptor.functionDescriptor = makeFunctionDescriptor(library: library, name: functionName, constantValues: nil)
            do { binaryFunctions.append(try await compiler.makeBinaryFunction(descriptor: descriptor, compilerTaskOptions: makeTaskOptions(archives: lookupArchives))) } catch {
                throw .init(subject: functionName, reason: .pipelineCompilationFailed(functionName, error as NSError))
            }
        }
        let linking = MTL4PipelineStageDynamicLinkingDescriptor()
        linking.binaryLinkedFunctions = binaryFunctions
        return linking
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
