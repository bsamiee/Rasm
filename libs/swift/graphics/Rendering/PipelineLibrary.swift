internal import Algorithms
internal import Concurrency
public import Foundation
@unsafe @preconcurrency public import Metal
internal import SchedulingLayout
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public actor PipelineLibrary {
    private struct SpecializationKey: Hashable {
        let request: RenderRequest
        let base: ObjectIdentifier
    }

    public static let bindingReflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]

    public nonisolated let device: any MTLDevice
    public nonisolated let library: any MTLLibrary
    private nonisolated let functionNames: Set<String>
    private nonisolated let compiler: any MTL4Compiler
    private let serializer: (any MTL4PipelineDataSetSerializer)?
    private nonisolated let lookupArchives: Mutex<[any MTL4Archive]>
    private nonisolated let capturesBinariesOnly: Bool
    private nonisolated let unsaved = Mutex(false)
    private nonisolated let kernels = PipelineCache<ComputeRequest, any MTLComputePipelineState>()
    private nonisolated let chainedKernels = PipelineCache<ComputeRequest, any MTLComputePipelineState>(limit: 64)
    private nonisolated let draws = PipelineCache<RenderRequest, any MTLRenderPipelineState>()
    private nonisolated let specializedDraws = PipelineCache<SpecializationKey, (base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState)>()
    private nonisolated let models = PipelineCache<ModelRequest, any MTL4MachineLearningPipelineState>()

    public init(device: any MTLDevice, bundle: ShaderBundle? = nil, capture: MTL4PipelineDataSetSerializerConfiguration = [], lookupArchives: [any MTL4Archive] = []) throws(RenderingError) {
        let bundle = bundle ?? .rendering
        let resources = bundle.resources
        let library = try RenderingError.bridging(as: { error in .libraryNotFound(resources.bundleURL, error) }, { try device.makeDefaultLibrary(bundle: resources) })
        let shipped =
            (capture.isEmpty || capture == .captureBinaries) && ProcessInfo.processInfo.environment["MTL_SHADER_VALIDATION"] != "1"
            ? resources.url(forResource: "default", withExtension: "mtl4archive") : nil
        let archives = shipped.flatMap { try? device.pipelineArchive(at: $0) }.map { [$0] + lookupArchives } ?? lookupArchives
        try self.init(device: device, library: library, digest: bundle.digest, capture: capture, lookupArchives: archives)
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
        let recording: (compiler: any MTL4Compiler, serializer: any MTL4PipelineDataSetSerializer)? =
            switch capture.isEmpty {
            case true: nil
            case false:
                try RenderingError.bridging(
                    as: { error in .creationFailed(.pipelineArchive, error) },
                    {
                        let (kept, descriptor) = (MTL4PipelineDataSetSerializerDescriptor(), MTL4CompilerDescriptor())
                        kept.configuration = capture
                        let serializer = device.makePipelineDataSetSerializer(descriptor: kept)
                        descriptor.label = "MetalPipeline.ArchivingCompiler"
                        descriptor.pipelineDataSetSerializer = serializer
                        return (try device.makeCompiler(descriptor: descriptor), serializer)
                    })
            }
        self.device = device
        self.library = library
        self.functionNames = functionNames
        compiler =
            switch recording {
            case let recording?: recording.compiler
            case nil: try device.sharedCompiler()
            }
        serializer = recording?.serializer
        capturesBinariesOnly = capture == .captureBinaries
        self.lookupArchives = Mutex(lookupArchives)
    }

    nonisolated func holds(_ function: String) -> Bool { functionNames.contains(function) }

    // --- [ARCHIVES]

    func flushArchive(to archives: PipelineArchives) throws(RenderingError) {
        switch unsaved.withLock({ exchange(&$0, with: false) }) {
        case false: ()
        case true:
            do throws(RenderingError) { try archives.save(serializeArchive(to:)) } catch {
                unsaved.withLock { $0 = true }
                throw error
            }
        }
    }

    public func loadArchive(at url: URL) throws(RenderingError) {
        let archive = try device.pipelineArchive(at: url)
        lookupArchives.withLock { $0.append(archive) }
    }

    public func serializeArchive(to url: URL) throws(RenderingError) { try serialize(to: url) { serializer in try serializer.serializeAsArchiveAndFlush(url: url) } }

    public func serializePipelineScript(to url: URL) throws(RenderingError) { try serialize(to: url) { serializer in try serializer.serializeAsPipelinesScript().write(to: url, options: .atomic) } }

    private func serialize(to url: URL, _ write: (any MTL4PipelineDataSetSerializer) throws(any Error) -> Void) throws(RenderingError) {
        switch serializer {
        case let serializer?: try RenderingError.bridging(as: { error in .archiveSerializationFailed(url, error) }, { try write(serializer) })
        case nil: throw .unavailable(.pipelineSerializer)
        }
    }

    // --- [REQUESTS]

    public func pipeline(for request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let request = try validated(request)
        return try await cache(for: request).value(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    public func pipeline(for request: RenderRequest, specializing base: (any MTLRenderPipelineState)? = nil) async throws(RenderingError) -> any MTLRenderPipelineState {
        let request = try validated(request)
        switch base {
        case nil: return try await draws.value(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
        case let base?:
            try RenderingError.require(base.device === device, .sameDevice)
            let key = SpecializationKey(request: request, base: ObjectIdentifier(base))
            return try await specializedDraws.value(for: key) { [self] () async throws(RenderingError) in (base, try await specialize(base, to: request)) }.pipeline
        }
    }

    public func pipeline(for request: ModelRequest) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        try validate(functions: [request.function])
        return try await models.value(for: request) { [library, compiler] () async throws(RenderingError) in
            let descriptor = try request.descriptor(in: library)
            do { return try await compiler.makeMachineLearningPipelineState(descriptor: descriptor) } catch { throw .pipelineCompilationFailed(request.function, error as NSError) }
        }
    }

    public nonisolated func prepared(_ request: ComputeRequest) throws(RenderingError) -> any MTLComputePipelineState {
        let request = try validated(request)
        switch try cache(for: request).ready(for: request, compile: { [self] () async throws(RenderingError) in try await compile(request) }) {
        case let pipeline?: return pipeline
        case nil: throw .unmet(.preparedPipeline(request.function))
        }
    }

    public nonisolated func prepared(_ request: RenderRequest) throws(RenderingError) -> any MTLRenderPipelineState {
        let request = try validated(request)
        switch try draws.ready(for: request, compile: { [self] () async throws(RenderingError) in try await compile(request) }) {
        case let pipeline?: return pipeline
        case nil: throw .unmet(.preparedPipeline(request.label))
        }
    }

    private nonisolated func cache(for request: ComputeRequest) -> PipelineCache<ComputeRequest, any MTLComputePipelineState> { request.linkage.chain == nil ? kernels : chainedKernels }

    // --- [DESCRIPTORS]

    public func pipeline(
        from descriptor: sending MTL4ComputePipelineDescriptor, label: String, reflection: MTL4ShaderReflection = PipelineLibrary.bindingReflection
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        descriptor.state(label, reflection)
        return try await compile(descriptor, label: label)
    }

    public func pipeline(
        from descriptor: sending MTL4PipelineDescriptor, label: String, reflection: MTL4ShaderReflection = PipelineLibrary.bindingReflection
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        descriptor.state(label, reflection)
        return try await compile(descriptor, label: label)
    }

    // --- [VALIDATION]

    private nonisolated func validated(_ request: ComputeRequest) throws(RenderingError) -> ComputeRequest {
        try validate(functions: [request.function] + request.binaryFunctions, linkage: request.linkage, constants: [request.constants])
        let captured = device.isCaptured ? request.binaryFunctions : []
        var request = request
        request.linkage.functions += captured
        request.binaryFunctions = Array(request.binaryFunctions.dropFirst(captured.count))
        return request
    }

    private nonisolated func validated(_ request: RenderRequest) throws(RenderingError) -> RenderRequest {
        try validate(functions: request.functions, linkage: request.linkage, constants: [request.constants, request.geometryConstants ?? [:]])
        let limit = Int(scheduling_color_limit)
        try RenderingError.require(request.attachments.count <= limit, .capacity(request.attachments.count, limit: limit))
        try RenderingError.require(request.sampleCount > 0 && device.supportsTextureSampleCount(request.sampleCount), .sampleCount(request.sampleCount))
        return request
    }

    private nonisolated func validate(functions: [String], linkage: FunctionLinkage = FunctionLinkage(), constants: [[Int: FunctionConstantValue]] = []) throws(RenderingError) {
        try RenderingError.require(linkage.chain.map { !$0.steps.isEmpty && $0.inputs > 1 } ?? true, .parameters)
        let values = constants + (linkage.chain?.steps.map(\.constants) ?? [])
        switch ((functions + linkage.names).first { !functionNames.contains($0) }, values.joined().lazy.map(\.key).filter { $0 < 0 }.min()) {
        case (let missing?, _): throw .functionNotFound([missing])
        case (nil, let index?): throw .unmet(.functionConstant(index))
        case (nil, nil): ()
        }
    }

    // --- [COMPILATION]

    private nonisolated func compile(_ request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let linked = try await request.binaryFunctions.concurrentMap(maxConcurrent: 1) { [self] function async throws(RenderingError) in try await binaryFunction(function) }
        let linking = MTL4PipelineStageDynamicLinkingDescriptor()
        linking.binaryLinkedFunctions = linked
        return try await compile(request.descriptor(in: library), label: request.function, linking: linked.isEmpty ? nil : linking)
    }

    private nonisolated func compile(_ request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState { try await compile(request.descriptor(in: library), label: request.label) }

    private nonisolated func binaryFunction(_ name: String) async throws(RenderingError) -> any MTL4BinaryFunction {
        let descriptor = MTL4BinaryFunctionDescriptor()
        (descriptor.name, descriptor.functionDescriptor) = (name, library.descriptor(of: name))
        do { return try await compiler.makeBinaryFunction(descriptor: descriptor, compilerTaskOptions: options()) } catch { throw .pipelineCompilationFailed(name, error as NSError) }
    }

    private nonisolated func compile(
        _ descriptor: sending MTL4ComputePipelineDescriptor, label: String, linking: sending MTL4PipelineStageDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        let isStored = capturesBinariesOnly && linking == nil
        switch isStored ? stored({ archive in try archive.makeComputePipelineState(descriptor: descriptor) }) : nil {
        case let pipeline?: return pipeline
        case nil: ()
        }
        let options = isStored ? nil : options()
        do {
            return switch compiler.pipelineDataSetSerializer {
            case nil: try await compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking, compilerTaskOptions: options)
            case .some: try capture { try compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking, compilerTaskOptions: options) }
            }
        } catch { throw .pipelineCompilationFailed(label, error as NSError) }
    }

    private nonisolated func compile(_ descriptor: sending MTL4PipelineDescriptor, label: String) async throws(RenderingError) -> any MTLRenderPipelineState {
        switch capturesBinariesOnly ? stored({ archive in try archive.makeRenderPipelineState(descriptor: descriptor) }) : nil {
        case let pipeline?: return pipeline
        case nil: ()
        }
        let options = capturesBinariesOnly ? nil : options()
        do {
            return switch compiler.pipelineDataSetSerializer {
            case nil: try await compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: options)
            case .some: try capture { try compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: options) }
            }
        } catch { throw .pipelineCompilationFailed(label, error as NSError) }
    }

    private nonisolated func specialize(_ base: any MTLRenderPipelineState, to request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState {
        let descriptor = request.descriptor(in: library)
        do {
            return switch compiler.pipelineDataSetSerializer {
            case nil: try await compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base)
            case .some: try capture { try compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base) }
            }
        } catch { throw .pipelineCompilationFailed(request.label, error as NSError) }
    }

    private nonisolated func stored<State>(_ make: (any MTL4Archive) throws(any Error) -> State) -> State? { lookupArchives.withLock { $0 }.firstNonNil { archive in try? make(archive) } }

    private nonisolated func options() -> MTL4CompilerTaskOptions? {
        let (options, archives) = (MTL4CompilerTaskOptions(), lookupArchives.withLock { $0 })
        options.lookupArchives = archives
        return archives.isEmpty ? nil : options
    }

    private nonisolated func capture<Value>(_ compile: () throws(any Error) -> Value) throws(any Error) -> Value {
        let pipeline = try autoreleasepool(invoking: compile)
        unsaved.withLock { $0 = true }
        return pipeline
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTL4PipelineDescriptor {
    fileprivate func state(_ name: String, _ reflection: MTL4ShaderReflection) {
        label = label ?? name
        let stated = options ?? MTL4PipelineOptions(reflection: [])
        stated.shaderReflection.formUnion(reflection)
        options = stated
    }
}
