public import Foundation
@unsafe @preconcurrency public import Metal
internal import Synchronization

// --- [MODELS] --------------------------------------------------------------------------

private final class FunctionConstantsKey: Hashable, Sendable {
    private let storage: Mutex<MTLFunctionConstantValues>
    private let cachedHash: Int

    init?(_ original: sending MTLFunctionConstantValues) {
        let copied = (original.copy() as? MTLFunctionConstantValues) ?? original
        if copied.isEqual(MTLFunctionConstantValues()) { return nil }
        self.cachedHash = copied.hash
        self.storage = Mutex(copied)
    }

    func copyValues() -> MTLFunctionConstantValues {
        storage.withLock { held in (held.copy() as? MTLFunctionConstantValues) ?? held }
    }

    static func == (lhs: FunctionConstantsKey, rhs: FunctionConstantsKey) -> Bool {
        if lhs === rhs { return true }
        guard lhs.cachedHash == rhs.cachedHash else { return false }
        let (first, second) = ObjectIdentifier(lhs) < ObjectIdentifier(rhs) ? (lhs, rhs) : (rhs, lhs)
        return first.storage.withLock { left in
            second.storage.withLock { right in left.isEqual(right) }
        }
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(cachedHash)
    }
}

private struct ComputePipelineKey: Hashable {
    let functionName: String
    let binaryLinkedFunctions: [String]
    let supportIndirectCommandBuffers: Bool
    let reflectionRawValue: UInt
    let constants: FunctionConstantsKey?
}

private struct RenderPipelineKey: Hashable {
    let vertexFunction: String
    let fragmentFunction: String
    let colorPixelFormats: [UInt]
    let blendingEnabled: [Bool]
    let constants: FunctionConstantsKey?
    let unspecialized: Bool
    let supportIndirectCommandBuffers: Bool
    let colorAttachmentMappingState: Int
    let reflectionRawValue: UInt
}

// --- [SERVICES] ------------------------------------------------------------------------

public actor PipelineLibrary {
    // --- [CONSTANTS]

    public static let effectsLibraryName = "Metal4Effects"

    // --- [STATE]

    public nonisolated let device: any MTLDevice
    public nonisolated let library: any MTLLibrary
    private let compiler: any MTL4Compiler
    private let archivingCompiler: (any MTL4Compiler)?
    private let serializer: (any MTL4PipelineDataSetSerializer)?
    private var lookupArchives: [any MTL4Archive]
    private var computeCache: [ComputePipelineKey: any MTLComputePipelineState] = [:]
    private var renderCache: [RenderPipelineKey: any MTLRenderPipelineState] = [:]
    private var inFlightCompute: [ComputePipelineKey: Task<Result<any MTLComputePipelineState, MetalPipelineError>, Never>] = [:]
    private var inFlightRender: [RenderPipelineKey: Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never>] = [:]

    public static func loadEffectsLibrary(device: any MTLDevice) throws(MetalPipelineError) -> any MTLLibrary {
        guard let url = Bundle.module.url(forResource: effectsLibraryName, withExtension: "metallib") else {
            throw MetalPipelineError(subject: "\(effectsLibraryName).metallib", reason: .libraryNotFound("Missing bundled \(effectsLibraryName).metallib resource"))
        }
        return try Result(catching: { try device.makeLibrary(URL: url) })
            .mapError { error in MetalPipelineError(subject: "\(effectsLibraryName).metallib", reason: .pipelineCompilationFailed(effectsLibraryName, error as NSError)) }
            .get()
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
        let compiler: any MTL4Compiler = try Result(catching: { try device.makeCompiler(descriptor: compilerDescriptor) })
            .mapError { error in MetalPipelineError(subject: "MTL4Compiler", reason: .resourceCreationFailed(error.localizedDescription)) }
            .get()
        let archivePair: (compiler: any MTL4Compiler, serializer: any MTL4PipelineDataSetSerializer)? =
            try captureBinariesForArchive
            ? Result(catching: {
                let serializerDescriptor = MTL4PipelineDataSetSerializerDescriptor()
                serializerDescriptor.configuration = .captureBinaries
                let createdSerializer = device.makePipelineDataSetSerializer(descriptor: serializerDescriptor)
                let archiveDescriptor = MTL4CompilerDescriptor()
                archiveDescriptor.label = "MetalPipeline.ArchivingCompiler"
                archiveDescriptor.pipelineDataSetSerializer = createdSerializer
                return (try device.makeCompiler(descriptor: archiveDescriptor), createdSerializer)
            })
            .mapError { error in MetalPipelineError(subject: "MTL4Compiler.Archive", reason: .resourceCreationFailed(error.localizedDescription)) }
            .get()
            : nil
        self.device = device
        self.library = resolvedLibrary
        self.compiler = compiler
        self.archivingCompiler = archivePair?.compiler
        self.serializer = archivePair?.serializer
        self.lookupArchives = lookupArchives
    }

    // --- [ARCHIVES]

    public func loadArchive(at url: URL) throws(MetalPipelineError) {
        let archive = try Result(catching: { try device.makeArchive(url: url) })
            .mapError { error in MetalPipelineError(subject: url.lastPathComponent, reason: .archiveSerializationFailed(url.lastPathComponent, error as NSError)) }
            .get()
        lookupArchives.append(archive)
    }

    public func serializeArchive(to url: URL) throws(MetalPipelineError) {
        guard let serializer else {
            throw MetalPipelineError(subject: url.lastPathComponent, reason: .resourceCreationFailed("MTL4PipelineDataSetSerializer not enabled"))
        }
        try Result(catching: { try serializer.serializeAsArchiveAndFlush(url: url) })
            .mapError { error in MetalPipelineError(subject: url.lastPathComponent, reason: .archiveSerializationFailed(url.lastPathComponent, error as NSError)) }
            .get()
    }

    // --- [PIPELINES]

    public func computePipeline(
        functionName: String,
        constantValues: sending MTLFunctionConstantValues? = nil,
        binaryLinkedFunctions: [String] = [],
        supportIndirectCommandBuffers: Bool = false,
        reflection: MTL4ShaderReflection = [],
    ) async throws(MetalPipelineError) -> any MTLComputePipelineState {
        guard library.functionNames.contains(functionName) else {
            throw MetalPipelineError(subject: functionName, reason: .functionNotFound(functionName))
        }
        if let missing = binaryLinkedFunctions.first(where: { name in !library.functionNames.contains(name) }) {
            throw MetalPipelineError(subject: missing, reason: .functionNotFound(missing))
        }
        let constants: FunctionConstantsKey? =
            if let constantValues {
                FunctionConstantsKey(constantValues)
            } else {
                nil
            }
        let key = ComputePipelineKey(
            functionName: functionName,
            binaryLinkedFunctions: binaryLinkedFunctions,
            supportIndirectCommandBuffers: supportIndirectCommandBuffers,
            reflectionRawValue: reflection.rawValue,
            constants: constants,
        )
        if let cached = computeCache[key] {
            return cached
        }

        let activeCompiler: any MTL4Compiler = functionName == TimestampPrimer.functionName ? compiler : (archivingCompiler ?? compiler)
        let archivesSnapshot = lookupArchives
        let librarySnapshot = library
        let deviceSnapshot = device

        let task: Task<Result<any MTLComputePipelineState, MetalPipelineError>, Never>
        if let existing = inFlightCompute[key] {
            task = existing
        } else {
            let created = Self.startComputeTask(
                device: deviceSnapshot,
                library: librarySnapshot,
                compiler: activeCompiler,
                archives: archivesSnapshot,
                functionName: functionName,
                constants: constants,
                binaryLinkedFunctions: binaryLinkedFunctions,
                supportIndirectCommandBuffers: supportIndirectCommandBuffers,
                reflection: reflection,
            )
            inFlightCompute[key] = created
            task = created
        }
        let outcome = await task.value
        inFlightCompute.removeValue(forKey: key)
        let pipeline = try outcome.get()
        computeCache[key] = pipeline
        return pipeline
    }

    public func renderPipeline(
        vertexFunction: String,
        fragmentFunction: String,
        colorPixelFormats: [MTLPixelFormat],
        blendingEnabled: [Bool] = [],
        functionConstants: sending MTLFunctionConstantValues? = nil,
        unspecialized: Bool = false,
        supportIndirectCommandBuffers: Bool = false,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState = .identity,
        reflection: MTL4ShaderReflection = [],
    ) async throws(MetalPipelineError) -> any MTLRenderPipelineState {
        guard library.functionNames.contains(vertexFunction) else {
            throw MetalPipelineError(subject: vertexFunction, reason: .functionNotFound(vertexFunction))
        }
        guard library.functionNames.contains(fragmentFunction) else {
            throw MetalPipelineError(subject: fragmentFunction, reason: .functionNotFound(fragmentFunction))
        }
        let constants: FunctionConstantsKey? =
            if let functionConstants {
                FunctionConstantsKey(functionConstants)
            } else {
                nil
            }
        let key = RenderPipelineKey(
            vertexFunction: vertexFunction,
            fragmentFunction: fragmentFunction,
            colorPixelFormats: colorPixelFormats.map(\.rawValue),
            blendingEnabled: blendingEnabled,
            constants: constants,
            unspecialized: unspecialized,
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
        let task: Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never>
        if let existing = inFlightRender[key] {
            task = existing
        } else {
            let created = Self.startRenderTask(
                library: librarySnapshot,
                compiler: activeCompiler,
                archives: archivesSnapshot,
                vertexFunction: vertexFunction,
                fragmentFunction: fragmentFunction,
                colorPixelFormats: colorPixelFormats,
                blendingEnabled: blendingEnabled,
                constants: constants,
                unspecialized: unspecialized,
                supportIndirectCommandBuffers: supportIndirectCommandBuffers,
                colorAttachmentMappingState: colorAttachmentMappingState,
                reflection: reflection,
            )
            inFlightRender[key] = created
            task = created
        }
        let outcome = await task.value
        inFlightRender.removeValue(forKey: key)
        let pipeline = try outcome.get()
        renderCache[key] = pipeline
        return pipeline
    }

    public func specializeRenderPipeline(
        _ basePipeline: any MTLRenderPipelineState,
        descriptor: sending MTL4RenderPipelineDescriptor,
    ) async throws(MetalPipelineError) -> any MTLRenderPipelineState {
        let label = descriptor.label ?? "SpecializedRenderPipeline"
        let activeCompiler = archivingCompiler ?? compiler
        return try await Self.compileSpecializedRenderPipeline(compiler: activeCompiler, basePipeline: basePipeline, descriptor: descriptor, label: label)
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

    private nonisolated static func startComputeTask(
        device: any MTLDevice,
        library: any MTLLibrary,
        compiler: any MTL4Compiler,
        archives: [any MTL4Archive],
        functionName: String,
        constants: FunctionConstantsKey?,
        binaryLinkedFunctions: [String],
        supportIndirectCommandBuffers: Bool,
        reflection: MTL4ShaderReflection,
    ) -> Task<Result<any MTLComputePipelineState, MetalPipelineError>, Never> {
        Task {
            do throws(MetalPipelineError) {
                let pipeline = try await compileComputePipeline(
                    device: device,
                    library: library,
                    compiler: compiler,
                    archives: archives,
                    functionName: functionName,
                    constantValues: constants?.copyValues(),
                    binaryLinkedFunctions: binaryLinkedFunctions,
                    supportIndirectCommandBuffers: supportIndirectCommandBuffers,
                    reflection: reflection,
                )
                return .success(pipeline)
            } catch {
                return .failure(error)
            }
        }
    }

    private nonisolated static func startRenderTask(
        library: any MTLLibrary,
        compiler: any MTL4Compiler,
        archives: [any MTL4Archive],
        vertexFunction: String,
        fragmentFunction: String,
        colorPixelFormats: [MTLPixelFormat],
        blendingEnabled: [Bool],
        constants: FunctionConstantsKey?,
        unspecialized: Bool,
        supportIndirectCommandBuffers: Bool,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState,
        reflection: MTL4ShaderReflection,
    ) -> Task<Result<any MTLRenderPipelineState, MetalPipelineError>, Never> {
        Task {
            do throws(MetalPipelineError) {
                let pipeline = try compileRenderPipeline(
                    library: library,
                    compiler: compiler,
                    archives: archives,
                    vertexFunction: vertexFunction,
                    fragmentFunction: fragmentFunction,
                    colorPixelFormats: colorPixelFormats,
                    blendingEnabled: blendingEnabled,
                    functionConstants: constants?.copyValues(),
                    unspecialized: unspecialized,
                    supportIndirectCommandBuffers: supportIndirectCommandBuffers,
                    colorAttachmentMappingState: colorAttachmentMappingState,
                    reflection: reflection,
                )
                return .success(pipeline)
            } catch {
                return .failure(error)
            }
        }
    }

    private nonisolated static func compileComputePipeline(
        device: any MTLDevice,
        library: any MTLLibrary,
        compiler: any MTL4Compiler,
        archives: [any MTL4Archive],
        functionName: String,
        constantValues: MTLFunctionConstantValues?,
        binaryLinkedFunctions: [String],
        supportIndirectCommandBuffers: Bool,
        reflection: MTL4ShaderReflection,
    ) async throws(MetalPipelineError) -> any MTLComputePipelineState {
        let pipelineDescriptor = MTL4ComputePipelineDescriptor()
        pipelineDescriptor.label = functionName
        pipelineDescriptor.computeFunctionDescriptor = makeFunctionDescriptor(library: library, name: functionName, constantValues: constantValues)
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
                    makeFunctionDescriptor(library: library, name: linkedName, constantValues: nil)
                }
                pipelineDescriptor.staticLinkingDescriptor = staticLinking
                dynamicLinking = nil
            case (false, false):
                pipelineDescriptor.supportBinaryLinking = true
                dynamicLinking = try await makeDynamicLinkingDescriptor(
                    functionNames: binaryLinkedFunctions,
                    library: library,
                    compiler: compiler,
                    lookupArchives: archives,
                )
        }

        let taskOptions = makeTaskOptions(archives: archives)
        return try Result(catching: { () throws -> any MTLComputePipelineState in
            if let dynamicLinking {
                try compiler.makeComputePipelineState(
                    descriptor: pipelineDescriptor,
                    dynamicLinkingDescriptor: dynamicLinking,
                    compilerTaskOptions: taskOptions,
                )
            } else {
                try compiler.makeComputePipelineState(
                    descriptor: pipelineDescriptor,
                    compilerTaskOptions: taskOptions,
                )
            }
        })
        .mapError { error in MetalPipelineError(subject: functionName, reason: .pipelineCompilationFailed(functionName, error as NSError)) }
        .get()
    }

    private nonisolated static func compileRenderPipeline(
        library: any MTLLibrary,
        compiler: any MTL4Compiler,
        archives: [any MTL4Archive],
        vertexFunction: String,
        fragmentFunction: String,
        colorPixelFormats: [MTLPixelFormat],
        blendingEnabled: [Bool],
        functionConstants: MTLFunctionConstantValues?,
        unspecialized: Bool,
        supportIndirectCommandBuffers: Bool,
        colorAttachmentMappingState: MTL4LogicalToPhysicalColorAttachmentMappingState,
        reflection: MTL4ShaderReflection,
    ) throws(MetalPipelineError) -> any MTLRenderPipelineState {
        let descriptor = MTL4RenderPipelineDescriptor()
        descriptor.label = "\(vertexFunction)+\(fragmentFunction)"
        descriptor.vertexFunctionDescriptor = makeFunctionDescriptor(library: library, name: vertexFunction, constantValues: functionConstants)
        descriptor.fragmentFunctionDescriptor = makeFunctionDescriptor(library: library, name: fragmentFunction, constantValues: functionConstants)
        descriptor.supportIndirectCommandBuffers = supportIndirectCommandBuffers ? .enabled : .disabled
        descriptor.colorAttachmentMappingState = colorAttachmentMappingState
        let options = MTL4PipelineOptions()
        options.shaderReflection = reflection
        descriptor.options = options

        for (index, pixelFormat) in colorPixelFormats.enumerated() {
            guard let attachment = descriptor.colorAttachments[index] else {
                throw MetalPipelineError(subject: vertexFunction, reason: .invalidPassUsage("Color attachment index \(index) out of range"))
            }
            attachment.pixelFormat = unspecialized ? .invalid : pixelFormat
            let blendOn = index < blendingEnabled.count && blendingEnabled[index]
            attachment.blendingState =
                switch (unspecialized, blendOn) {
                    case (true, _): .unspecialized
                    case (false, true): .enabled
                    case (false, false): .disabled
                }
            if !unspecialized, blendOn {
                attachment.sourceRGBBlendFactor = .one
                attachment.destinationRGBBlendFactor = .oneMinusSourceAlpha
                attachment.rgbBlendOperation = .add
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationAlphaBlendFactor = .oneMinusSourceAlpha
                attachment.alphaBlendOperation = .add
            }
        }

        let taskOptions = makeTaskOptions(archives: archives)
        return try Result(catching: { () throws -> any MTLRenderPipelineState in
            try compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: taskOptions)
        })
        .mapError { error in MetalPipelineError(subject: descriptor.label ?? vertexFunction, reason: .pipelineCompilationFailed(vertexFunction, error as NSError)) }
        .get()
    }

    @concurrent
    private static func compileSpecializedRenderPipeline(
        compiler: any MTL4Compiler,
        basePipeline: any MTLRenderPipelineState,
        descriptor: sending MTL4RenderPipelineDescriptor,
        label: String,
    ) async throws(MetalPipelineError) -> any MTLRenderPipelineState {
        try Result(catching: { () throws -> any MTLRenderPipelineState in
            try compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: basePipeline)
        })
        .mapError { error in MetalPipelineError(subject: label, reason: .pipelineCompilationFailed(label, error as NSError)) }
        .get()
    }

    private static func makeFunctionDescriptor(
        library: any MTLLibrary,
        name: String,
        constantValues: MTLFunctionConstantValues?,
    ) -> MTL4FunctionDescriptor {
        let base = MTL4LibraryFunctionDescriptor()
        base.library = library
        base.name = name
        let specialized = MTL4SpecializedFunctionDescriptor()
        specialized.functionDescriptor = base
        specialized.constantValues = constantValues ?? MTLFunctionConstantValues()
        return specialized
    }

    @concurrent
    private static func makeDynamicLinkingDescriptor(
        functionNames: [String],
        library: any MTLLibrary,
        compiler: any MTL4Compiler,
        lookupArchives: [any MTL4Archive],
    ) async throws(MetalPipelineError) -> MTL4PipelineStageDynamicLinkingDescriptor {
        let taskOptions = makeTaskOptions(archives: lookupArchives)
        let binaryFunctions: [any MTL4BinaryFunction] = try functionNames.map { functionName throws(MetalPipelineError) in
            let binaryDescriptor = MTL4BinaryFunctionDescriptor()
            binaryDescriptor.name = functionName
            binaryDescriptor.functionDescriptor = makeFunctionDescriptor(library: library, name: functionName, constantValues: nil)
            return try Result(catching: { () throws -> any MTL4BinaryFunction in
                try compiler.makeBinaryFunction(descriptor: binaryDescriptor, compilerTaskOptions: taskOptions)
            })
            .mapError { error in MetalPipelineError(subject: functionName, reason: .pipelineCompilationFailed(functionName, error as NSError)) }
            .get()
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
