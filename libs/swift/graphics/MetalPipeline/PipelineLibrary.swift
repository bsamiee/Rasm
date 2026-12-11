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

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.representation == rhs.representation
    }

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

    fileprivate func apply(to attachment: MTL4RenderPipelineColorAttachmentDescriptor) {
        switch blendTraits {
            case .none:
                attachment.blendingState = self == .unspecialized ? .unspecialized : .disabled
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

public struct FunctionConstants: Hashable, Sendable, ExpressibleByDictionaryLiteral {
    public private(set) var values: [Int: FunctionConstantValue]

    public var isEmpty: Bool {
        values.isEmpty
    }

    public init(_ values: [Int: FunctionConstantValue] = [:]) {
        self.values = values
    }

    public init(dictionaryLiteral elements: (Int, FunctionConstantValue)...) {
        self.values = Dictionary(elements, uniquingKeysWith: { _, latest in latest })
    }

    public subscript(index: Int) -> FunctionConstantValue? {
        get { values[index] }
        set { values[index] = newValue }
    }

    public mutating func set(_ value: FunctionConstantValue, at index: Int) {
        values[index] = value
    }

    package func makeMTLFunctionConstantValues() -> MTLFunctionConstantValues {
        let constants = MTLFunctionConstantValues()
        for (index, value) in values {
            switch value {
                case .bool(var flag):
                    withUnsafePointer(to: &flag) { ptr in unsafe constants.setConstantValue(ptr, type: .bool, index: index) }
                case .int32(var scalar):
                    withUnsafePointer(to: &scalar) { ptr in unsafe constants.setConstantValue(ptr, type: .int, index: index) }
                case .uint32(var scalar):
                    withUnsafePointer(to: &scalar) { ptr in unsafe constants.setConstantValue(ptr, type: .uint, index: index) }
                case .float(var scalar):
                    withUnsafePointer(to: &scalar) { ptr in unsafe constants.setConstantValue(ptr, type: .float, index: index) }
            }
        }
        return constants
    }
}

private struct ComputePipelineKey: Hashable {
    let functionName: String
    let binaryLinkedFunctions: [String]
    let supportIndirectCommandBuffers: Bool
    let reflectionRawValue: UInt
    let constants: FunctionConstants?
}

private struct RenderPipelineKey: Hashable {
    let vertexFunction: String
    let fragmentFunction: String
    let colorPixelFormats: [UInt]
    let blendModes: [PipelineBlendMode]
    let rasterSampleCount: Int
    let writeMasks: [UInt]
    let constants: FunctionConstants?
    let supportIndirectCommandBuffers: Bool
    let colorAttachmentMappingState: Int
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
        self.colorAttachments = (0..<8).map { index in
            descriptor.colorAttachments[index].map(AttachmentSpecializationKey.init)
        }
    }
}

private struct MachineLearningPipelineKey: Hashable {
    let functionName: String
    let inputDimensions: [Int: [Int]]
    let reflectionRawValue: UInt
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor PipelineLibrary {
    // --- [CONSTANTS]

    public static let effectsLibraryName = "Metal4Effects"

    // --- [STATE]

    public nonisolated let device: any MTLDevice
    public nonisolated let library: any MTLLibrary
    private nonisolated let functionNames: Set<String>
    private nonisolated let functionsWithConstants: Set<String>
    private let compiler: any MTL4Compiler
    private let archivingCompiler: (any MTL4Compiler)?
    private let serializer: (any MTL4PipelineDataSetSerializer)?
    private var lookupArchives: [any MTL4Archive]
    private var computeCache: [ComputePipelineKey: any MTLComputePipelineState] = [:]
    private var renderCache: [RenderPipelineKey: any MTLRenderPipelineState] = [:]
    private var specializedRenderCache: [SpecializationKey: (base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState)] = [:]
    private var mlCache: [MachineLearningPipelineKey: any MTL4MachineLearningPipelineState] = [:]
    private var inFlightCompute: [ComputePipelineKey: Task<Result<any MTLComputePipelineState, MetalPipelineError>, Never>] = [:]
    private var inFlightRender: [RenderPipelineKey: Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never>] = [:]
    private var inFlightSpecializedRender: [SpecializationKey: Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never>] = [:]
    private var inFlightML: [MachineLearningPipelineKey: Task<Result<any MTL4MachineLearningPipelineState, MetalPipelineError>, Never>] = [:]

    public static func loadEffectsLibrary(device: any MTLDevice) throws(MetalPipelineError) -> any MTLLibrary {
        guard let url = Bundle.module.url(forResource: effectsLibraryName, withExtension: "metallib") else {
            throw MetalPipelineError(subject: "\(effectsLibraryName).metallib", reason: .libraryNotFound("Missing bundled \(effectsLibraryName).metallib resource"))
        }
        return try mapMetalError(subject: "\(effectsLibraryName).metallib", { error in .pipelineCompilationFailed(effectsLibraryName, error as NSError) }) {
            try device.makeLibrary(URL: url)
        }
    }

    public init(
        device: any MTLDevice,
        library: (any MTLLibrary)? = nil,
        captureBinariesForArchive: Bool = false,
        lookupArchives: [any MTL4Archive] = [],
    ) throws(MetalPipelineError) {
        guard device.supportsFamily(.metal4) else {
            throw MetalPipelineError(subject: "PipelineLibrary", reason: .metal4Unsupported)
        }
        let resolvedLibrary: any MTLLibrary =
            switch library {
                case .some(let provided): provided
                case .none: try Self.loadEffectsLibrary(device: device)
            }
        let compilerDescriptor = MTL4CompilerDescriptor()
        compilerDescriptor.label = "MetalPipeline.Compiler"
        let compiler = try mapMetalError(subject: "MTL4Compiler", { error in .resourceCreationFailed(error.localizedDescription) }) {
            try device.makeCompiler(descriptor: compilerDescriptor)
        }
        let archivePair: (compiler: any MTL4Compiler, serializer: any MTL4PipelineDataSetSerializer)? =
            switch captureBinariesForArchive {
                case false:
                    nil
                case true:
                    try mapMetalError(subject: "MTL4Compiler.Archive", { error in .resourceCreationFailed(error.localizedDescription) }) {
                        let serializerDescriptor = MTL4PipelineDataSetSerializerDescriptor()
                        serializerDescriptor.configuration = .captureBinaries
                        let createdSerializer = device.makePipelineDataSetSerializer(descriptor: serializerDescriptor)
                        let archiveDescriptor = MTL4CompilerDescriptor()
                        archiveDescriptor.label = "MetalPipeline.ArchivingCompiler"
                        archiveDescriptor.pipelineDataSetSerializer = createdSerializer
                        return (try device.makeCompiler(descriptor: archiveDescriptor), createdSerializer)
                    }
            }
        let resolvedNames = Set(resolvedLibrary.functionNames)
        let specializedNames = Set(
            resolvedNames.filter { name in
                resolvedLibrary.makeFunction(name: name)?.functionConstantsDictionary.isEmpty == false
            }
        )
        self.device = device
        self.library = resolvedLibrary
        self.functionNames = resolvedNames
        self.functionsWithConstants = specializedNames
        self.compiler = compiler
        self.archivingCompiler = archivePair?.compiler
        self.serializer = archivePair?.serializer
        self.lookupArchives = lookupArchives
    }

    // --- [ARCHIVES]

    public func loadArchive(at url: URL) throws(MetalPipelineError) {
        let archive = try mapMetalError(subject: url.lastPathComponent, { error in .archiveSerializationFailed(url.lastPathComponent, error as NSError) }) {
            try device.makeArchive(url: url)
        }
        lookupArchives.append(archive)
    }

    public func serializeArchive(to url: URL) throws(MetalPipelineError) {
        guard let serializer else {
            throw MetalPipelineError(subject: url.lastPathComponent, reason: .resourceCreationFailed("MTL4PipelineDataSetSerializer not enabled"))
        }
        try mapMetalError(subject: url.lastPathComponent, { error in .archiveSerializationFailed(url.lastPathComponent, error as NSError) }) {
            try serializer.serializeAsArchiveAndFlush(url: url)
        }
    }

    // --- [PIPELINES]

    public func computePipeline(
        functionName: String,
        constantValues: FunctionConstants? = nil,
        binaryLinkedFunctions: [String] = [],
        supportIndirectCommandBuffers: Bool = false,
        reflection: MTL4ShaderReflection = [],
    ) async throws(MetalPipelineError) -> any MTLComputePipelineState {
        guard functionNames.contains(functionName) else {
            throw MetalPipelineError(subject: functionName, reason: .functionNotFound(functionName))
        }
        if let missing = binaryLinkedFunctions.first(where: { name in !functionNames.contains(name) }) {
            throw MetalPipelineError(subject: missing, reason: .functionNotFound(missing))
        }
        if let index = constantValues?.values.keys.first(where: { $0 < 0 }) {
            throw MetalPipelineError(subject: functionName, reason: .invalidPassUsage("Invalid function constant index \(index)"))
        }
        let normalizedConstants = constantValues.flatMap { values in values.isEmpty ? nil : values }
        let key = ComputePipelineKey(
            functionName: functionName,
            binaryLinkedFunctions: binaryLinkedFunctions,
            supportIndirectCommandBuffers: supportIndirectCommandBuffers,
            reflectionRawValue: reflection.rawValue,
            constants: normalizedConstants,
        )
        if let cached = computeCache[key] {
            return cached
        }

        let activeCompiler: any MTL4Compiler = functionName == TimestampPrimer.functionName ? compiler : (archivingCompiler ?? compiler)
        let archivesSnapshot = lookupArchives
        let librarySnapshot = library
        let deviceSnapshot = device
        let specializedSnapshot = functionsWithConstants

        let task: Task<Result<any MTLComputePipelineState, MetalPipelineError>, Never> =
            switch inFlightCompute[key] {
                case .some(let existing):
                    existing
                case .none:
                    {
                        let created = Self.launch { () throws(MetalPipelineError) in
                            try Self.compileComputePipeline(
                                device: deviceSnapshot,
                                library: librarySnapshot,
                                functionsWithConstants: specializedSnapshot,
                                compiler: activeCompiler,
                                archives: archivesSnapshot,
                                functionName: functionName,
                                constantValues: normalizedConstants,
                                binaryLinkedFunctions: binaryLinkedFunctions,
                                supportIndirectCommandBuffers: supportIndirectCommandBuffers,
                                reflection: reflection,
                            )
                        }
                        inFlightCompute[key] = created
                        return created
                    }()
            }
        let outcome = await task.value
        if inFlightCompute[key] == task {
            inFlightCompute[key] = nil
        }
        let pipeline = try outcome.get()
        computeCache[key] = pipeline
        return pipeline
    }

    public func renderPipeline(
        vertexFunction: String,
        fragmentFunction: String,
        colorPixelFormats: [MTLPixelFormat],
        blendModes: [PipelineBlendMode] = [],
        rasterSampleCount: Int = 1,
        writeMasks: [MTLColorWriteMask] = [],
        functionConstants: FunctionConstants? = nil,
        unspecialized: Bool = false,
        supportIndirectCommandBuffers: Bool = false,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState = .identity,
        reflection: MTL4ShaderReflection = [],
    ) async throws(MetalPipelineError) -> any MTLRenderPipelineState {
        guard functionNames.contains(vertexFunction) else {
            throw MetalPipelineError(subject: vertexFunction, reason: .functionNotFound(vertexFunction))
        }
        guard functionNames.contains(fragmentFunction) else {
            throw MetalPipelineError(subject: fragmentFunction, reason: .functionNotFound(fragmentFunction))
        }
        guard colorPixelFormats.count <= 8 else {
            throw MetalPipelineError(subject: vertexFunction, reason: .invalidPassUsage("Render pipelines support at most eight color attachments"))
        }
        guard rasterSampleCount > 0, device.supportsTextureSampleCount(rasterSampleCount) else {
            throw MetalPipelineError(subject: vertexFunction, reason: .invalidPassUsage("Unsupported raster sample count \(rasterSampleCount)"))
        }
        let resolvedFormats = unspecialized ? colorPixelFormats.map { _ in MTLPixelFormat.invalid } : colorPixelFormats
        let resolvedBlendModes: [PipelineBlendMode] = colorPixelFormats.indices.map { index in
            unspecialized ? .unspecialized : (index < blendModes.count ? blendModes[index] : .disabled)
        }
        let resolvedWriteMasks = colorPixelFormats.indices.map { index in index < writeMasks.count ? writeMasks[index] : .all }
        if let index = functionConstants?.values.keys.first(where: { $0 < 0 }) {
            throw MetalPipelineError(subject: vertexFunction, reason: .invalidPassUsage("Invalid function constant index \(index)"))
        }
        let normalizedConstants = functionConstants.flatMap { values in values.isEmpty ? nil : values }
        let key = RenderPipelineKey(
            vertexFunction: vertexFunction,
            fragmentFunction: fragmentFunction,
            colorPixelFormats: resolvedFormats.map(\.rawValue),
            blendModes: resolvedBlendModes,
            rasterSampleCount: rasterSampleCount,
            writeMasks: resolvedWriteMasks.map(\.rawValue),
            constants: normalizedConstants,
            supportIndirectCommandBuffers: supportIndirectCommandBuffers,
            colorAttachmentMappingState: colorAttachmentMappingState.rawValue,
            reflectionRawValue: reflection.rawValue,
        )
        if let cached = renderCache[key] {
            return cached
        }

        let activeCompiler = archivingCompiler ?? compiler
        let archivesSnapshot = lookupArchives
        let librarySnapshot = library
        let specializedSnapshot = functionsWithConstants
        let task: Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never> =
            switch inFlightRender[key] {
                case .some(let existing):
                    existing
                case .none:
                    {
                        let created = Self.launch { () throws(MetalPipelineError) in
                            try Self.compileRenderPipeline(
                                library: librarySnapshot,
                                functionsWithConstants: specializedSnapshot,
                                compiler: activeCompiler,
                                archives: archivesSnapshot,
                                vertexFunction: vertexFunction,
                                fragmentFunction: fragmentFunction,
                                colorPixelFormats: resolvedFormats,
                                blendModes: resolvedBlendModes,
                                rasterSampleCount: rasterSampleCount,
                                writeMasks: resolvedWriteMasks,
                                functionConstants: normalizedConstants,
                                supportIndirectCommandBuffers: supportIndirectCommandBuffers,
                                colorAttachmentMappingState: colorAttachmentMappingState,
                                reflection: reflection,
                            )
                        }
                        inFlightRender[key] = created
                        return created
                    }()
            }
        let outcome = await task.value
        if inFlightRender[key] == task {
            inFlightRender[key] = nil
        }
        let pipeline = try outcome.get()
        renderCache[key] = pipeline
        return pipeline
    }

    public func specializeRenderPipeline(
        _ basePipeline: any MTLRenderPipelineState,
        descriptor: sending MTL4RenderPipelineDescriptor,
    ) async throws(MetalPipelineError) -> any MTLRenderPipelineState {
        let key = SpecializationKey(basePipeline: basePipeline, descriptor: descriptor)
        if let cached = specializedRenderCache[key] {
            return cached.pipeline
        }
        let label = descriptor.label ?? "SpecializedRenderPipeline"
        let activeCompiler = archivingCompiler ?? compiler
        let task: Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never> =
            switch inFlightSpecializedRender[key] {
                case .some(let existing):
                    existing
                case .none:
                    {
                        let created = Self.startSpecializedRenderTask(
                            compiler: activeCompiler,
                            basePipeline: basePipeline,
                            descriptor: descriptor,
                            label: label,
                        )
                        inFlightSpecializedRender[key] = created
                        return created
                    }()
            }
        let outcome = await task.value
        if inFlightSpecializedRender[key] == task {
            inFlightSpecializedRender[key] = nil
        }
        let pipeline = try outcome.get()
        specializedRenderCache[key] = (basePipeline, pipeline)
        return pipeline
    }

    public func stitchedComputePipeline(
        graph: sending MTLFunctionStitchingGraph,
        functions: [String],
        label: String? = nil,
        supportIndirectCommandBuffers: Bool = false,
        reflection: MTL4ShaderReflection = [],
    ) async throws(MetalPipelineError) -> any MTLComputePipelineState {
        if let missing = functions.first(where: { name in !functionNames.contains(name) }) {
            throw MetalPipelineError(subject: missing, reason: .functionNotFound(missing))
        }
        let resolvedLabel = label ?? graph.functionName
        let stitched = MTL4StitchedFunctionDescriptor()
        stitched.functionGraph = graph
        stitched.functionDescriptors = functions.map { name in
            Self.makeFunctionDescriptor(
                library: library,
                name: name,
                constantValues: nil,
                requiresSpecialization: functionsWithConstants.contains(name),
            )
        }
        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.label = resolvedLabel
        pipelineDescriptor.computeFunctionDescriptor = stitched
        pipelineDescriptor.supportIndirectCommandBuffers = supportIndirectCommandBuffers ? .enabled : .disabled
        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection
        pipelineDescriptor.options = options
        let activeCompiler = archivingCompiler ?? compiler
        let taskOptions = Self.makeTaskOptions(archives: lookupArchives)
        return try await Self.compileStitchedComputePipeline(
            compiler: activeCompiler,
            descriptor: pipelineDescriptor,
            taskOptions: taskOptions,
            label: resolvedLabel,
        )
    }

    public func machineLearningPipeline(
        functionName: String = "main",
        inputDimensions: [Int: [Int]] = [:],
        reflection: MTL4ShaderReflection = [.bindingInfo],
    ) async throws(MetalPipelineError) -> any MTL4MachineLearningPipelineState {
        guard functionNames.contains(functionName) else {
            throw MetalPipelineError(subject: functionName, reason: .functionNotFound(functionName))
        }
        let key = MachineLearningPipelineKey(
            functionName: functionName,
            inputDimensions: inputDimensions,
            reflectionRawValue: reflection.rawValue,
        )
        if let cached = mlCache[key] {
            return cached
        }
        let activeCompiler = archivingCompiler ?? compiler
        let librarySnapshot = library
        let specializedSnapshot = functionsWithConstants
        let task: Task<Result<any MTL4MachineLearningPipelineState, MetalPipelineError>, Never> =
            switch inFlightML[key] {
                case .some(let existing):
                    existing
                case .none:
                    {
                        let created = Self.launch { () throws(MetalPipelineError) in
                            try Self.compileMachineLearningPipeline(
                                library: librarySnapshot,
                                functionsWithConstants: specializedSnapshot,
                                compiler: activeCompiler,
                                functionName: functionName,
                                inputDimensions: inputDimensions,
                                reflection: reflection,
                            )
                        }
                        inFlightML[key] = created
                        return created
                    }()
            }
        let outcome = await task.value
        if inFlightML[key] == task {
            inFlightML[key] = nil
        }
        let pipeline = try outcome.get()
        mlCache[key] = pipeline
        return pipeline
    }

    public func reflectComputeBindings(functionName: String) async throws(MetalPipelineError) -> [any MTLBinding] {
        let pipeline = try await computePipeline(functionName: functionName, reflection: [.bindingInfo, .bufferTypeInfo])
        return pipeline.reflection?.bindings ?? []
    }

    public func makeTimestampPrimer() async throws(MetalPipelineError) -> TimestampPrimer {
        let pipeline = try await computePipeline(functionName: TimestampPrimer.functionName)
        return TimestampPrimer(pipeline: pipeline)
    }

    // --- [COMPILATION]

    private nonisolated static func launch<Value: Sendable>(
        _ compile: @escaping @Sendable () throws(MetalPipelineError) -> Value
    ) -> Task<Result<Value, MetalPipelineError>, Never> {
        Task {
            do throws(MetalPipelineError) {
                return .success(try compile())
            } catch {
                return .failure(error)
            }
        }
    }

    private nonisolated static func compileStitchedComputePipeline(
        compiler: any MTL4Compiler,
        descriptor: sending MTL4ComputePipelineDescriptor,
        taskOptions: sending MTL4CompilerTaskOptions?,
        label: String,
    ) async throws(MetalPipelineError) -> any MTLComputePipelineState {
        let task = Task<Result<any MTLComputePipelineState, MetalPipelineError>, Never> {
            do {
                return .success(try compiler.makeComputePipelineState(descriptor: descriptor, compilerTaskOptions: taskOptions))
            } catch {
                return .failure(MetalPipelineError(subject: label, reason: .pipelineCompilationFailed(label, error as NSError)))
            }
        }
        return try await task.value.get()
    }

    private nonisolated static func startSpecializedRenderTask(
        compiler: any MTL4Compiler,
        basePipeline: any MTLRenderPipelineState,
        descriptor: sending MTL4RenderPipelineDescriptor,
        label: String,
    ) -> Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never> {
        Task {
            do {
                return .success(try compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: basePipeline))
            } catch {
                return .failure(MetalPipelineError(subject: label, reason: .pipelineCompilationFailed(label, error as NSError)))
            }
        }
    }

    private nonisolated static func compileComputePipeline(
        device: any MTLDevice,
        library: any MTLLibrary,
        functionsWithConstants: Set<String>,
        compiler: any MTL4Compiler,
        archives: [any MTL4Archive],
        functionName: String,
        constantValues: FunctionConstants?,
        binaryLinkedFunctions: [String],
        supportIndirectCommandBuffers: Bool,
        reflection: MTL4ShaderReflection,
    ) throws(MetalPipelineError) -> any MTLComputePipelineState {
        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.label = functionName
        pipelineDescriptor.computeFunctionDescriptor = makeFunctionDescriptor(
            library: library,
            name: functionName,
            constantValues: constantValues,
            requiresSpecialization: functionsWithConstants.contains(functionName),
        )
        pipelineDescriptor.supportIndirectCommandBuffers = supportIndirectCommandBuffers ? .enabled : .disabled
        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection
        pipelineDescriptor.options = options

        let dynamicLinking: MTL4PipelineStageDynamicLinkingDescriptor?
        switch (binaryLinkedFunctions.isEmpty, GPUCapture.isCaptureDevice(device)) {
            case (true, _):
                dynamicLinking = nil
            case (false, true):
                let staticLinking = MTL4StaticLinkingDescriptor()
                staticLinking.functionDescriptors = binaryLinkedFunctions.map { linkedName in
                    makeFunctionDescriptor(
                        library: library,
                        name: linkedName,
                        constantValues: nil,
                        requiresSpecialization: functionsWithConstants.contains(linkedName),
                    )
                }
                pipelineDescriptor.staticLinkingDescriptor = staticLinking
                dynamicLinking = nil
            case (false, false):
                pipelineDescriptor.supportBinaryLinking = true
                dynamicLinking = try makeDynamicLinkingDescriptor(
                    functionNames: binaryLinkedFunctions,
                    library: library,
                    functionsWithConstants: functionsWithConstants,
                    compiler: compiler,
                    lookupArchives: archives,
                )
        }

        let taskOptions = makeTaskOptions(archives: archives)
        do {
            return switch dynamicLinking {
                case .some(let linking):
                    try compiler.makeComputePipelineState(
                        descriptor: pipelineDescriptor,
                        dynamicLinkingDescriptor: linking,
                        compilerTaskOptions: taskOptions,
                    )
                case .none:
                    try compiler.makeComputePipelineState(
                        descriptor: pipelineDescriptor,
                        compilerTaskOptions: taskOptions,
                    )
            }
        } catch {
            throw MetalPipelineError(subject: functionName, reason: .pipelineCompilationFailed(functionName, error as NSError))
        }
    }

    private nonisolated static func compileRenderPipeline(
        library: any MTLLibrary,
        functionsWithConstants: Set<String>,
        compiler: any MTL4Compiler,
        archives: [any MTL4Archive],
        vertexFunction: String,
        fragmentFunction: String,
        colorPixelFormats: [MTLPixelFormat],
        blendModes: [PipelineBlendMode],
        rasterSampleCount: Int,
        writeMasks: [MTLColorWriteMask],
        functionConstants: FunctionConstants?,
        supportIndirectCommandBuffers: Bool,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState,
        reflection: MTL4ShaderReflection,
    ) throws(MetalPipelineError) -> any MTLRenderPipelineState {
        let descriptor = MTL4RenderPipelineDescriptor()
        descriptor.label = "\(vertexFunction)+\(fragmentFunction)"
        descriptor.vertexFunctionDescriptor = makeFunctionDescriptor(
            library: library,
            name: vertexFunction,
            constantValues: functionConstants,
            requiresSpecialization: functionsWithConstants.contains(vertexFunction),
        )
        descriptor.fragmentFunctionDescriptor = makeFunctionDescriptor(
            library: library,
            name: fragmentFunction,
            constantValues: functionConstants,
            requiresSpecialization: functionsWithConstants.contains(fragmentFunction),
        )
        descriptor.rasterSampleCount = rasterSampleCount
        descriptor.supportIndirectCommandBuffers = supportIndirectCommandBuffers ? .enabled : .disabled
        descriptor.colorAttachmentMappingState = colorAttachmentMappingState
        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection
        descriptor.options = options

        for (index, pixelFormat) in colorPixelFormats.enumerated() {
            guard let attachment = descriptor.colorAttachments[index] else {
                throw MetalPipelineError(subject: vertexFunction, reason: .invalidPassUsage("Color attachment index \(index) out of range"))
            }
            attachment.pixelFormat = pixelFormat
            blendModes[index].apply(to: attachment)
            attachment.writeMask = writeMasks[index]
        }

        let taskOptions = makeTaskOptions(archives: archives)
        do {
            return try compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: taskOptions)
        } catch {
            throw MetalPipelineError(subject: descriptor.label ?? vertexFunction, reason: .pipelineCompilationFailed(vertexFunction, error as NSError))
        }
    }

    private nonisolated static func compileMachineLearningPipeline(
        library: any MTLLibrary,
        functionsWithConstants: Set<String>,
        compiler: any MTL4Compiler,
        functionName: String,
        inputDimensions: [Int: [Int]],
        reflection: MTL4ShaderReflection,
    ) throws(MetalPipelineError) -> any MTL4MachineLearningPipelineState {
        let descriptor = MTL4MachineLearningPipelineDescriptor()
        descriptor.label = functionName
        descriptor.machineLearningFunctionDescriptor = makeFunctionDescriptor(
            library: library,
            name: functionName,
            constantValues: nil,
            requiresSpecialization: functionsWithConstants.contains(functionName),
        )
        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection
        descriptor.options = options
        for (bufferIndex, dimensions) in inputDimensions {
            guard bufferIndex >= 0, dimensions.allSatisfy({ $0 > 0 }), let extents = MTLTensorExtents(dimensions) else {
                throw MetalPipelineError(subject: functionName, reason: .invalidPassUsage("Invalid tensor extents at buffer index \(bufferIndex)"))
            }
            descriptor.setInputDimensions(extents, bufferIndex: bufferIndex)
        }
        do {
            return try compiler.makeMachineLearningPipelineState(descriptor: descriptor)
        } catch {
            throw MetalPipelineError(subject: functionName, reason: .pipelineCompilationFailed(functionName, error as NSError))
        }
    }

    private static func makeFunctionDescriptor(
        library: any MTLLibrary,
        name: String,
        constantValues: FunctionConstants?,
        requiresSpecialization: Bool,
    ) -> MTL4FunctionDescriptor {
        let base = MTL4LibraryFunctionDescriptor()
        base.library = library
        base.name = name
        let hasValues = constantValues.map { values in !values.isEmpty } ?? false
        guard requiresSpecialization || hasValues else {
            return base
        }
        let specialized = MTL4SpecializedFunctionDescriptor()
        specialized.functionDescriptor = base
        specialized.constantValues = constantValues?.makeMTLFunctionConstantValues() ?? MTLFunctionConstantValues()
        return specialized
    }

    private static func makeDynamicLinkingDescriptor(
        functionNames: [String],
        library: any MTLLibrary,
        functionsWithConstants: Set<String>,
        compiler: any MTL4Compiler,
        lookupArchives: [any MTL4Archive],
    ) throws(MetalPipelineError) -> MTL4PipelineStageDynamicLinkingDescriptor {
        let taskOptions = makeTaskOptions(archives: lookupArchives)
        var binaryFunctions: [any MTL4BinaryFunction] = []
        binaryFunctions.reserveCapacity(functionNames.count)
        for functionName in functionNames {
            let binaryDescriptor = MTL4BinaryFunctionDescriptor()
            binaryDescriptor.name = functionName
            binaryDescriptor.functionDescriptor = makeFunctionDescriptor(
                library: library,
                name: functionName,
                constantValues: nil,
                requiresSpecialization: functionsWithConstants.contains(functionName),
            )
            do {
                binaryFunctions.append(try compiler.makeBinaryFunction(descriptor: binaryDescriptor, compilerTaskOptions: taskOptions))
            } catch {
                throw MetalPipelineError(subject: functionName, reason: .pipelineCompilationFailed(functionName, error as NSError))
            }
        }
        let linking = MTL4PipelineStageDynamicLinkingDescriptor()
        linking.binaryLinkedFunctions = binaryFunctions
        return linking
    }

    private static func makeTaskOptions(archives: [any MTL4Archive]) -> MTL4CompilerTaskOptions? {
        guard !archives.isEmpty else { return nil }
        let options = MTL4CompilerTaskOptions()
        options.lookupArchives = archives
        return options
    }
}
