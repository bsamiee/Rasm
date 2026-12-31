internal import Algorithms
internal import Concurrency
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
@unsafe @preconcurrency public import Metal
internal import SchedulingLayout
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public actor PipelineLibrary {
    private struct SpecializationKey: Hashable {
        let request: RenderRequest
        let base: ObjectIdentifier
    }

    private struct Signature: Sendable {
        let types: [Int: MTLDataType]
        let required: Set<Int>

        init(_ function: (any MTLFunction)?) {
            let constants = function?.functionConstantsDictionary ?? [:]
            types = Dictionary(constants.values.map { ($0.index, $0.type) }, uniquingKeysWith: { first, _ in first })
            required = Set(constants.values.lazy.filter(\.required).map(\.index))
        }
    }

    public static let bindingReflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]

    public nonisolated let device: any MTLDevice
    public nonisolated let library: any MTLLibrary

    private nonisolated let functionNames: Set<String>
    nonisolated let records = ReflectedRecords()
    private nonisolated let signatures = Mutex<[String: Signature]>([:])

    private let executor = DispatchSerialQueue(label: String(reflecting: PipelineLibrary.self))
    private let compiler: any MTL4Compiler
    private let serializer: (any MTL4PipelineDataSetSerializer)?
    private var lookupArchives: [any MTL4Archive]
    private nonisolated let recording: MTL4PipelineDataSetSerializerConfiguration
    private var pending: (stage: URL, destination: URL, archives: PipelineArchives?)?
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
        let serializer = capture.isEmpty ? nil : device.pipelineSerializer(capturing: capture)
        self.device = device
        self.library = library
        self.functionNames = functionNames
        compiler =
            switch serializer {
            case let serializer?: try device.compiler(labeled: "\(String(reflecting: PipelineLibrary.self)).\(capture)", recording: serializer)
            case nil: try device.sharedCompiler()
            }
        self.serializer = serializer
        recording = capture
        self.lookupArchives = lookupArchives
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe executor.asUnownedSerialExecutor() }

    // --- [SHADERS]

    nonisolated func holds(_ function: String) -> Bool { functionNames.contains(function) }

    nonisolated func descriptor(of name: String, constants: [Int: FunctionConstantValue] = [:], specializedName: String? = nil) -> MTL4FunctionDescriptor {
        let function = MTL4LibraryFunctionDescriptor()
        (function.library, function.name) = (library, name)
        let signature = signature(of: name)
        func specialized() -> MTL4SpecializedFunctionDescriptor {
            let (specialized, values) = (MTL4SpecializedFunctionDescriptor(), MTLFunctionConstantValues())
            constants.forEach { index, value in (signature.types[index] == nil ? nil : value)?.set(on: values, at: index) }
            (specialized.functionDescriptor, specialized.constantValues, specialized.specializedName) = (function, values, specializedName)
            return specialized
        }
        return signature.types.isEmpty ? function : specialized()
    }

    private nonisolated func signature(of name: String) -> Signature {
        switch signatures.withLock({ $0[name] }) {
        case let signature?: return signature
        case nil:
            let signature = Signature(library.makeFunction(name: name))
            signatures.withLock { $0[name] = signature }
            return signature
        }
    }

    // --- [REQUIREMENTS]

    private nonisolated func validated(_ request: ComputeRequest) throws(RenderingError) -> ComputeRequest {
        try require(request.requiredFunctions, linkage: request.linkage)
        try require(request.constants, for: [request.function])
        try request.binaryFunctions.forEach { name throws(RenderingError) in try require([:], for: [name]) }
        let limit = request.maxTotalThreadsPerThreadgroup
        let group = request.requiredThreadsPerThreadgroup.map(MTLSize.init) ?? .one
        try RenderingError.require(limit >= 0 && group.fits(limit == 0 ? .max : limit, within: device.maxThreadsPerThreadgroup), .parameters)
        try RenderingError.require(!(request.forwardProgressUsage == .weak && request.optimizeForPersistentKernel), .parameters)
        let captured = device.isCaptured ? request.binaryFunctions : []
        var request = request
        request.linkage.functions += captured
        request.binaryFunctions = Array(request.binaryFunctions.dropFirst(captured.count))
        return request
    }

    private nonisolated func validated(_ request: RenderRequest) throws(RenderingError) -> RenderRequest {
        try require(request.requiredFunctions, linkage: request.linkage)
        try require(request.geometryConstants ?? request.constants, for: request.geometryConstants == nil ? request.functions : request.stages.functions)
        try request.geometryConstants.map { _ throws(RenderingError) in try require(request.constants, for: [request.fragment].compactMap(\.self)) }
        let limit = Int(scheduling_color_limit)
        try RenderingError.require(request.attachments.count <= limit, .capacity(request.attachments.count, limit: limit))
        try RenderingError.require(request.sampleCount > 0 && device.supportsTextureSampleCount(request.sampleCount), .sampleCount(request.sampleCount))
        try RenderingError.require(request.amplification == 1 || request.amplification > 1 && device.supportsVertexAmplificationCount(request.amplification), .parameters)
        try RenderingError.require(request == request.applicable, .parameters)
        return request
    }

    private nonisolated func require(_ names: [String], linkage: FunctionLinkage = FunctionLinkage()) throws(RenderingError) {
        let missing = names.filter { name in !holds(name) }
        try RenderingError.require(missing.isEmpty, .functionNotFound(missing))
        try RenderingError.require(linkage.chain.map { chain in !chain.steps.isEmpty && chain.inputs > 1 && !chain.name.isEmpty } ?? true, .parameters)
        try linkage.functions.forEach { name throws(RenderingError) in try require([:], for: [name]) }
        try linkage.chain?.functions.forEach { step throws(RenderingError) in try require(step.constants, for: [step.name]) }
    }

    private nonisolated func require(_ constants: [Int: FunctionConstantValue], for names: [String]) throws(RenderingError) {
        let declared = names.map(signature(of:))
        let missing = declared.flatMap(\.required).filter { index in constants[index] == nil }
        let invalid = constants.filter { index, value in
            let types = declared.compactMap { signature in signature.types[index] }
            return types.isEmpty || types.contains { type in type != value.type }
        }
        try (missing + invalid.keys).min().map { index in RenderingError.unmet(.functionConstant(index)) }?.raise()
    }

    // --- [REQUESTS]

    public nonisolated func pipeline(for request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let request = try validated(request)
        return try await cache(for: request).value(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    public nonisolated func pipeline(for request: RenderRequest, specializing base: (any MTLRenderPipelineState)? = nil) async throws(RenderingError) -> any MTLRenderPipelineState {
        let request = try validated(request)
        switch base {
        case nil: return try await draws.value(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
        case let base?:
            try RenderingError.require(base.device === device, .sameDevice)
            let key = SpecializationKey(request: request, base: ObjectIdentifier(base))
            return try await specializedDraws.value(for: key) { () async throws(RenderingError) in (base, try await self.specialize(base, to: request)) }.pipeline
        }
    }

    public nonisolated func pipeline(for request: ModelRequest) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        try require([request.function])
        return try await models.value(for: request) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    public nonisolated func prepared(_ request: ComputeRequest) throws(RenderingError) -> any MTLComputePipelineState {
        let request = try validated(request)
        return try cache(for: request).prepared(for: request, requiring: .preparedPipeline(request.function)) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    public nonisolated func prepared(_ request: RenderRequest) throws(RenderingError) -> any MTLRenderPipelineState {
        let request = try validated(request)
        return try draws.prepared(for: request, requiring: .preparedPipeline(request.label)) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    private nonisolated func cache(for request: ComputeRequest) -> PipelineCache<ComputeRequest, any MTLComputePipelineState> { request.linkage.chain == nil ? kernels : chainedKernels }

    // --- [DESCRIPTORS]

    public func pipeline(
        from descriptor: sending MTL4ComputePipelineDescriptor, label: String, reflection: MTL4ShaderReflection = PipelineLibrary.bindingReflection,
        linking: sending MTL4PipelineStageDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        descriptor.state(label, reflection)
        return try await compile(descriptor, label: descriptor.label ?? label, linking: linking)
    }

    public func pipeline(
        from descriptor: sending MTL4PipelineDescriptor, label: String, reflection: MTL4ShaderReflection = PipelineLibrary.bindingReflection,
        linking: sending MTL4RenderPipelineDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        descriptor.state(label, reflection)
        return try await compile(descriptor, label: descriptor.label ?? label, linking: linking)
    }

    // --- [COMPILATION]

    private func compile(_ request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let linked = try await request.binaryFunctions.concurrentMap(maxConcurrent: serializer == nil ? nil : 1) { [self] function async throws(RenderingError) in try await binaryFunction(function) }
        let linking = MTL4PipelineStageDynamicLinkingDescriptor()
        linking.binaryLinkedFunctions = linked
        return try await compile(request.descriptor(in: self), label: request.function, linking: linked.isEmpty ? nil : linking)
    }

    private func compile(_ request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState { try await compile(request.descriptor(in: self), label: request.label) }

    private func compile(_ request: ModelRequest) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        let descriptor = try request.descriptor(in: self)
        switch serializer {
        case nil: do { return try await compiler.makeMachineLearningPipelineState(descriptor: descriptor) } catch { throw .pipelineCompilationFailed(request.function, error as NSError) }
        case .some: return try recorded(request.function) { _, _ in try compiler.makeMachineLearningPipelineState(descriptor: descriptor) }
        }
    }

    private func binaryFunction(_ name: String) async throws(RenderingError) -> any MTL4BinaryFunction {
        let function = MTL4BinaryFunctionDescriptor()
        (function.name, function.functionDescriptor) = (name, descriptor(of: name))
        switch serializer {
        case nil: do { return try await compiler.makeBinaryFunction(descriptor: function, compilerTaskOptions: options()) } catch { throw .pipelineCompilationFailed(name, error as NSError) }
        case .some: return try recorded(name) { _, options in try compiler.makeBinaryFunction(descriptor: function, compilerTaskOptions: options) }
        }
    }

    private func compile(
        _ descriptor: sending MTL4ComputePipelineDescriptor, label: String, linking: sending MTL4PipelineStageDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        switch serializer {
        case nil:
            do { return try await compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking, compilerTaskOptions: options()) } catch {
                throw .pipelineCompilationFailed(label, error as NSError)
            }
        case .some:
            return try recorded(
                label, reflecting: descriptor.options, { state in state.reflection != nil },
                { archive, options in
                    switch (archive, linking) {
                    case (let archive?, let linking?): try archive.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking)
                    case (let archive?, nil): try archive.makeComputePipelineState(descriptor: descriptor)
                    case (nil, _): try compiler.makeComputePipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking, compilerTaskOptions: options)
                    }
                })
        }
    }

    private func compile(
        _ descriptor: sending MTL4PipelineDescriptor, label: String, linking: sending MTL4RenderPipelineDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        switch serializer {
        case nil:
            do { return try await compiler.makeRenderPipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking, compilerTaskOptions: options()) } catch {
                throw .pipelineCompilationFailed(label, error as NSError)
            }
        case .some:
            return try recorded(
                label, reflecting: descriptor.options, { state in state.reflection != nil },
                { archive, options in
                    switch (archive, linking) {
                    case (let archive?, let linking?): try archive.makeRenderPipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking)
                    case (let archive?, nil): try archive.makeRenderPipelineState(descriptor: descriptor)
                    case (nil, _): try compiler.makeRenderPipelineState(descriptor: descriptor, dynamicLinkingDescriptor: linking, compilerTaskOptions: options)
                    }
                })
        }
    }

    private func specialize(_ base: any MTLRenderPipelineState, to request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState {
        let descriptor = request.descriptor(in: self)
        switch serializer {
        case nil:
            do { return try await compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base) } catch { throw .pipelineCompilationFailed(request.label, error as NSError) }
        case .some: return try recorded(request.label) { _, _ in try compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base) }
        }
    }

    private func options() -> sending MTL4CompilerTaskOptions? {
        let options = MTL4CompilerTaskOptions()
        options.lookupArchives = lookupArchives
        return lookupArchives.isEmpty ? nil : options
    }

    private func recorded<State>(
        _ label: String, reflecting options: MTL4PipelineOptions?, _ reflects: (State) -> Bool, _ make: ((any MTL4Archive)?, MTL4CompilerTaskOptions?) throws(any Error) -> State
    ) throws(RenderingError) -> State {
        let isPlain = options?.shaderReflection.isEmpty ?? true
        let stored = (recording == .captureBinaries ? lookupArchives : []).firstNonNil { archive in (try? make(archive, nil)).flatMap { stored in isPlain || reflects(stored) ? stored : nil } }
        return switch stored {
        case let stored?: stored
        case nil: try recorded(label, lookup: recording != .captureBinaries, make)
        }
    }

    private func recorded<State>(_ label: String, lookup: Bool = true, _ make: ((any MTL4Archive)?, MTL4CompilerTaskOptions?) throws(any Error) -> State) throws(RenderingError) -> State {
        let made = try RenderingError.bridging(as: { error in .pipelineCompilationFailed(label, error) }, { try autoreleasepool { try make(nil, lookup ? options() : nil) } })
        unsaved.withLock { unsaved in unsaved = true }
        return made
    }

    // --- [ARCHIVES]

    public func loadArchive(at url: URL) throws(RenderingError) { lookupArchives.append(try device.pipelineArchive(at: url)) }

    public func serializeArchive(to url: URL) throws(RenderingError) {
        try publish()
        try serialize(to: url, archives: nil)
    }

    public func serializePipelineScript(to url: URL) throws(RenderingError) {
        let serializer = try RenderingError.require(recording.contains(.captureDescriptors) ? serializer : nil, or: .unavailable(.pipelineSerializer))
        try RenderingError.bridging(as: { error in .archiveSerializationFailed(url, error) }, { try serializer.serializeAsPipelinesScript().write(to: url, options: .atomic) })
    }

    func flushArchive(to archives: PipelineArchives) throws(RenderingError) {
        try publish()
        try (unsaved.withLock(\.self) ? archives.next() : nil).map { url throws(RenderingError) in try serialize(to: url, archives: archives) }
    }

    private func serialize(to destination: URL, archives: PipelineArchives?) throws(RenderingError) {
        let refusal: (NSError) -> RenderingError = { error in .archiveSerializationFailed(destination, error) }
        let serializer = try RenderingError.require(recording.contains(.captureBinaries) ? serializer : nil, or: .unavailable(.pipelineSerializer))
        let stage = destination.deletingLastPathComponent().appending(component: ".\(UUID().uuidString).metallib")
        let claimed = unsaved.withLock { unsaved in exchange(&unsaved, with: false) }
        try Result { () throws(RenderingError) in try RenderingError.bridging(as: refusal) { try serializer.serializeAsArchiveAndFlush(url: stage) } }.mapError { error in
            try? stage.localPath.unlink()
            unsaved.withLock { unsaved in unsaved = unsaved || claimed }
            return error
        }.get()
        pending = (stage, destination, archives)
        try publish()
    }

    private func publish() throws(RenderingError) {
        try pending.map { stage, destination, archives throws(RenderingError) in
            try RenderingError.bridging(
                as: { error in .archiveSerializationFailed(destination, error) }, { try stage.localPath.rename(to: destination.localPath, options: archives == nil ? [] : .exclusive) })
            pending = nil
            archives?.prune(keeping: destination)
        }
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
