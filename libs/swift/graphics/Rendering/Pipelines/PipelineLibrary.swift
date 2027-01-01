internal import Algorithms
internal import Concurrency
internal import Containers
internal import Dispatch
internal import Encoding
internal import Files
public import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import SchedulingLayout
internal import Synchronization
internal import System

// --- [TYPES] ---------------------------------------------------------------------------

public actor PipelineLibrary {
    @MemberwiseInit(.public) public struct CacheLimits: Equatable, Sendable {
        public var compute: Int? = nil
        public var chained: Int? = 64
        public var render: Int? = nil
        public var specializations: Int? = nil
        public var models: Int? = nil
        public var reflection: Int = 256
        public var archivesPerLibrary: Int = 8
        public var libraryVersions: Int = 6
    }

    private struct SpecializationKey: Hashable {
        let request: RenderRequest
        let base: ObjectIdentifier
    }

    private enum Destination {
        case file(URL)
        case directory(PipelineArchives)
    }

    public static let bindingReflection: MTL4ShaderReflection = [.bindingInfo, .bufferTypeInfo]

    public nonisolated var device: any MTLDevice { library.device }
    public nonisolated let library: any MTLLibrary

    private nonisolated let functionNames: Set<String>
    nonisolated let records: ReflectedRecords
    private nonisolated let signatures: Mutex<BoundedCache<String, [Int: (type: MTLDataType, required: Bool)]>>

    private let executor = DispatchSerialQueue(label: String(reflecting: PipelineLibrary.self))
    private let compiler: any MTL4Compiler
    private var lookupArchives: [any MTL4Archive]
    private let recording: MTL4PipelineDataSetSerializerConfiguration
    private var pending: (stage: URL, destination: URL, archives: PipelineArchives?)?
    private var pendingScript: Data?
    private var unsaved = false

    private let cacheLimits: CacheLimits
    private var binaries: PipelineCache<String, any MTL4BinaryFunction>
    private nonisolated let kernels: PipelineCache<ComputeRequest, any MTLComputePipelineState>
    private nonisolated let chainedKernels: PipelineCache<ComputeRequest, any MTLComputePipelineState>
    private nonisolated let draws: PipelineCache<RenderRequest, any MTLRenderPipelineState>
    private nonisolated let specializedDraws: PipelineCache<SpecializationKey, (base: any MTLRenderPipelineState, pipeline: any MTLRenderPipelineState)>
    private nonisolated let models: PipelineCache<ModelRequest, any MTL4MachineLearningPipelineState>

    public init(
        device: any MTLDevice, bundle: ShaderBundle? = nil, capture: MTL4PipelineDataSetSerializerConfiguration = [], lookupArchives: [any MTL4Archive] = [], cacheLimits: CacheLimits = .init()
    ) throws(RenderingError) {
        let bundle = bundle ?? .rendering
        let resources = bundle.resources
        let library = try RenderingError.bridging(as: { error in .libraryNotFound(resources.bundleURL, error) }, { try device.makeDefaultLibrary(bundle: resources) })
        let shipped = capture.contains(.captureDescriptors) ? nil : bundle.archive
        let archives = shipped.flatMap { try? device.pipelineArchive(at: $0) }.map { [$0] + lookupArchives } ?? lookupArchives
        try self.init(library: library, digest: bundle.digest, capture: capture, lookupArchives: archives, cacheLimits: cacheLimits)
    }

    public init(
        library: any MTLLibrary, digest: UInt64? = nil, capture: MTL4PipelineDataSetSerializerConfiguration = [], lookupArchives: [any MTL4Archive] = [], cacheLimits: CacheLimits = .init()
    ) throws(RenderingError) {
        let device = library.device
        let functionNames = Set(library.functionNames)
        switch ShaderBundle.refusal(of: functionNames, for: digest) {
        case _ where !device.supportsFamily(.metal4): throw .metal4Unsupported
        case let refusal?: throw .unmet(refusal)
        case nil: ()
        }
        self.library = library
        self.functionNames = functionNames
        self.cacheLimits = cacheLimits
        binaries = PipelineCache(limit: cacheLimits.compute)
        kernels = PipelineCache(limit: cacheLimits.compute)
        chainedKernels = PipelineCache(limit: cacheLimits.chained)
        draws = PipelineCache(limit: cacheLimits.render)
        specializedDraws = PipelineCache(limit: cacheLimits.specializations)
        models = PipelineCache(limit: cacheLimits.models)
        records = ReflectedRecords(limit: cacheLimits.reflection)
        signatures = Mutex(BoundedCache(capacity: cacheLimits.reflection))
        compiler =
            try capture.isEmpty ? device.sharedCompiler() : device.compiler(labeled: "\(String(reflecting: PipelineLibrary.self)).\(capture)", recording: device.pipelineSerializer(capturing: capture))
        recording = capture
        self.lookupArchives = lookupArchives
    }

    public nonisolated var unownedExecutor: UnownedSerialExecutor { unsafe executor.asUnownedSerialExecutor() }

    // --- [SHADERS] ---------------------------------------------------------------------

    nonisolated func holds(_ function: String) -> Bool { functionNames.contains(function) }

    nonisolated func descriptor(of name: String, constants: [Int: FunctionConstantValue] = [:], specializedName: String? = nil) -> MTL4FunctionDescriptor {
        let function = MTL4LibraryFunctionDescriptor()
        (function.library, function.name) = (library, name)
        let signature = signature(of: name)
        func specialized() -> MTL4SpecializedFunctionDescriptor {
            let (specialized, values) = (MTL4SpecializedFunctionDescriptor(), MTLFunctionConstantValues())
            signature.keys.forEach { index in constants[index]?.set(on: values, at: index) }
            (specialized.functionDescriptor, specialized.constantValues, specialized.specializedName) = (function, values, specializedName)
            return specialized
        }
        return signature.isEmpty ? function : specialized()
    }

    private nonisolated func signature(of name: String) -> [Int: (type: MTLDataType, required: Bool)] {
        signatures.value(forKey: name) {
            let constants = library.makeFunction(name: name)?.functionConstantsDictionary ?? [:]
            return Dictionary(constants.values.lazy.map { ($0.index, (type: $0.type, required: $0.required)) }) { first, next in (first.type, first.required || next.required) }
        }
    }

    // --- [REQUIREMENTS] ----------------------------------------------------------------

    private nonisolated func require(_ request: ComputeRequest) throws(RenderingError) {
        try require(request.requiredFunctions, linking: [request.linkage])
        try require(request.constants, for: [request.function])
        try require([:], for: request.binaryFunctions)
        let limit = request.maxTotalThreadsPerThreadgroup
        let group = request.requiredThreadsPerThreadgroup.map(MTLSize.init) ?? .one
        try RenderingError.require(limit >= 0 && group.fits(limit == 0 ? .max : limit, within: device.maxThreadsPerThreadgroup), .parameters)
        try RenderingError.require(!(request.forwardProgressUsage == .weak && request.optimizeForPersistentKernel), .parameters)
    }

    private nonisolated func linked(_ request: ComputeRequest) -> ComputeRequest {
        switch request.binaryFunctions {
        case let names where !names.isEmpty && MTLCaptureManager.shared().isCapturing:
            var request = request
            request.linkage.functions += exchange(&request.binaryFunctions, with: [])
            return request
        default: return request
        }
    }

    private nonisolated func require(_ request: RenderRequest) throws(RenderingError) {
        try require(request.requiredFunctions, linking: request.linkages)
        switch request.geometryConstants {
        case nil: try require(request.constants, for: request.functions)
        case let geometry?:
            try require(geometry, for: request.stages.functions)
            try require(request.constants, for: [request.fragment].compactMap(\.self))
        }
        let limit = Int(scheduling_color_limit)
        try RenderingError.require(request.attachments.count <= limit, .capacity(request.attachments.count, limit: limit))
        try RenderingError.require(request.sampleCount > 0 && device.supportsTextureSampleCount(request.sampleCount), .sampleCount(request.sampleCount))
        try RenderingError.require(request.amplification == 1 || request.amplification > 1 && device.supportsVertexAmplificationCount(request.amplification), .parameters)
        try RenderingError.require(request.appliesToStages, .parameters)
    }

    private nonisolated func require(_ names: [String], linking linkages: [FunctionLinkage] = []) throws(RenderingError) {
        let missing = names.filter { name in !holds(name) }
        try RenderingError.require(missing.isEmpty, .functionNotFound(missing))
        try linkages.forEach { linkage throws(RenderingError) in
            _ = try linkage.chain?.inputCount
            let linked = linkage.linked
            lazy var declared = Set(linked)
            try RenderingError.require(linkage.groups.values.joined().allSatisfy { $0 == linkage.chain?.name || declared.contains($0) }, .parameters)
            try require([:], for: linked)
            try linkage.chain?.functions.forEach { step throws(RenderingError) in try require(step.constants, for: [step.name]) }
        }
    }

    private nonisolated func require(_ constants: [Int: FunctionConstantValue], for names: [String]) throws(RenderingError) {
        let declared = names.map(signature(of:))
        let unknown = constants.keys.lazy.filter { index in declared.allSatisfy { signature in signature[index] == nil } }
        let invalid = declared.lazy.flatMap { signature in
            signature.lazy.compactMap { index, entry -> Int? in
                let matches = constants[index].map { value in value.type == entry.type } ?? !entry.required
                return matches ? nil : index
            }
        }
        try chain(unknown, invalid).min().map { index in RenderingError.unmet(.functionConstant(index)) }?.raise()
    }

    // --- [REQUESTS] --------------------------------------------------------------------

    public nonisolated func pipeline(for request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let request = linked(request)
        return try await cache(for: request).value(for: request, admitting: require) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    public nonisolated func pipeline(for request: RenderRequest, specializing base: (any MTLRenderPipelineState)? = nil) async throws(RenderingError) -> any MTLRenderPipelineState {
        switch base {
        case nil: return try await draws.value(for: request, admitting: require) { [self] () async throws(RenderingError) in try await compile(request) }
        case let base?:
            try RenderingError.require(base.device === device, .sameDevice)
            let key = SpecializationKey(request: request, base: ObjectIdentifier(base))
            return try await specializedDraws.value(
                for: key, admitting: { key throws(RenderingError) in try require(key.request) }, compile: { [self] () async throws(RenderingError) in (base, try await specialize(base, to: request)) }
            ).pipeline
        }
    }

    public nonisolated func pipeline(for request: ModelRequest) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        try await models.value(
            for: request, admitting: { request throws(RenderingError) in try require([request.function]) }, compile: { [self] () async throws(RenderingError) in try await compile(request) })
    }

    public nonisolated func prepared(_ request: ComputeRequest) throws(RenderingError) -> any MTLComputePipelineState {
        let request = linked(request)
        return try cache(for: request).prepared(for: request, requiring: .preparedPipeline(request.function), admitting: require) { [self] () async throws(RenderingError) in try await compile(request)
        }
    }

    public nonisolated func prepared(_ request: RenderRequest) throws(RenderingError) -> any MTLRenderPipelineState {
        try draws.prepared(for: request, requiring: .preparedPipeline(request.label), admitting: require) { [self] () async throws(RenderingError) in try await compile(request) }
    }

    private nonisolated func cache(for request: ComputeRequest) -> PipelineCache<ComputeRequest, any MTLComputePipelineState> { request.linkage.chain == nil ? kernels : chainedKernels }

    // --- [DESCRIPTORS] -----------------------------------------------------------------

    public func binaryFunction(from descriptor: sending MTL4BinaryFunctionDescriptor) async throws(RenderingError) -> any MTL4BinaryFunction {
        let name = descriptor.name
        switch descriptor.functionDescriptor {
        case let source as MTL4LibraryFunctionDescriptor where descriptor.options.isEmpty && source.library === library && source.name == name && holds(name) && signature(of: name).isEmpty:
            return try await binaryFunction(named: name)
        default: return try await compile(descriptor)
        }
    }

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

    // --- [COMPILATION] -----------------------------------------------------------------

    private func binaryFunction(named name: String) async throws(RenderingError) -> any MTL4BinaryFunction {
        try await binaries.value(for: name) { [self] () async throws(RenderingError) in
            let function = MTL4BinaryFunctionDescriptor()
            (function.name, function.functionDescriptor) = (name, descriptor(of: name))
            return try await compile(function)
        }
    }

    private func compile(_ descriptor: sending MTL4BinaryFunctionDescriptor) async throws(RenderingError) -> any MTL4BinaryFunction {
        try await compile(
            descriptor.name, descriptor, archived: { archive, function in try archive.makeBinaryFunction(descriptor: function) },
            recording: { function in try compiler.makeBinaryFunction(descriptor: function, compilerTaskOptions: nil) },
            directly: { function, options in try await compiler.makeBinaryFunction(descriptor: function, compilerTaskOptions: options) })
    }

    private func compile(_ request: ComputeRequest) async throws(RenderingError) -> any MTLComputePipelineState {
        let linked = try await request.binaryFunctions.concurrentMap(maxConcurrent: recording.isEmpty ? nil : 1) { [self] name async throws(RenderingError) in try await binaryFunction(named: name) }
        let linking = linked.isEmpty ? nil : MTL4PipelineStageDynamicLinkingDescriptor()
        linking?.binaryLinkedFunctions = linked
        return try await compile(request.descriptor(in: self), label: request.function, linking: linking)
    }

    private func compile(_ request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState { try await compile(request.descriptor(in: self), label: request.label) }

    private func compile(_ request: ModelRequest) async throws(RenderingError) -> any MTL4MachineLearningPipelineState {
        try await compile(
            request.function, request.descriptor(in: self), recording: { descriptor in try compiler.makeMachineLearningPipelineState(descriptor: descriptor) },
            directly: { descriptor, _ in try await compiler.makeMachineLearningPipelineState(descriptor: descriptor) })
    }

    private func compile(
        _ descriptor: sending MTL4ComputePipelineDescriptor, label: String, linking: sending MTL4PipelineStageDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLComputePipelineState {
        try await compile(
            label, (descriptor: descriptor, linking: linking),
            archived: { archive, input in
                let stored = try archive.makeComputePipelineState(descriptor: input.descriptor, dynamicLinkingDescriptor: input.linking)
                return input.descriptor.options?.shaderReflection.isEmpty != false || stored.reflection != nil ? stored : nil
            }, recording: { input in try compiler.makeComputePipelineState(descriptor: input.descriptor, dynamicLinkingDescriptor: input.linking, compilerTaskOptions: nil) },
            directly: { input, options in try await compiler.makeComputePipelineState(descriptor: input.descriptor, dynamicLinkingDescriptor: input.linking, compilerTaskOptions: options) })
    }

    private func compile(
        _ descriptor: sending MTL4PipelineDescriptor, label: String, linking: sending MTL4RenderPipelineDynamicLinkingDescriptor? = nil
    ) async throws(RenderingError) -> any MTLRenderPipelineState {
        try await compile(
            label, (descriptor: descriptor, linking: linking),
            archived: { archive, input in
                let stored = try archive.makeRenderPipelineState(descriptor: input.descriptor, dynamicLinkingDescriptor: input.linking)
                return input.descriptor.options?.shaderReflection.isEmpty != false || stored.reflection != nil ? stored : nil
            }, recording: { input in try compiler.makeRenderPipelineState(descriptor: input.descriptor, dynamicLinkingDescriptor: input.linking, compilerTaskOptions: nil) },
            directly: { input, options in try await compiler.makeRenderPipelineState(descriptor: input.descriptor, dynamicLinkingDescriptor: input.linking, compilerTaskOptions: options) })
    }

    private func specialize(_ base: any MTLRenderPipelineState, to request: RenderRequest) async throws(RenderingError) -> any MTLRenderPipelineState {
        try await compile(
            request.label, request.descriptor(specializing: base), recording: { descriptor in try compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base) },
            directly: { descriptor, _ in try await compiler.makeRenderPipelineStateBySpecialization(descriptor: descriptor, pipeline: base) })
    }

    private func compile<Input, State: Sendable>(
        _ label: String, _ input: sending Input, archived: ((any MTL4Archive, Input) throws(any Error) -> State?)? = nil, recording capture: (Input) throws(any Error) -> State,
        directly make: (sending Input, sending MTL4CompilerTaskOptions?) async throws(any Error) -> State
    ) async throws(RenderingError) -> State {
        do {
            switch recording {
            case []:
                let options = lookupArchives.isEmpty || archived == nil ? nil : MTL4CompilerTaskOptions()
                options?.lookupArchives = lookupArchives
                return try await make(input, options)
            default:
                let lookup = recording == .captureBinaries ? archived : nil
                let (state, compiled) = try autoreleasepool { [lookupArchives] in
                    switch lookup.flatMap({ load in lookupArchives.firstNonNil { archive in try? load(archive, input) } }) {
                    case let stored?: (stored, false)
                    case nil: (try capture(input), true)
                    }
                }
                unsaved = unsaved || (compiled && recording.contains(.captureBinaries))
                return state
            }
        } catch { throw .pipelineCompilationFailed(label, error as NSError) }
    }

    // --- [ARCHIVES] --------------------------------------------------------------------

    public func loadArchive(at url: URL) throws(RenderingError) {
        lookupArchives.append(try device.pipelineArchive(at: url))
        binaries = PipelineCache(limit: cacheLimits.compute)
    }

    public func serializeArchive(to url: URL) throws(RenderingError) { try serialize(.file(url)) }
    func flushArchive(to archives: PipelineArchives) throws(RenderingError) { try serialize(.directory(archives)) }

    public func serializePipelineScript(to url: URL) throws(RenderingError) {
        let serializer = try RenderingError.require(recording.contains(.captureDescriptors) ? compiler.pipelineDataSetSerializer : nil, or: .unavailable(.pipelineSerializer))
        try RenderingError.archiving(at: url) {
            let bytes = try pendingScript ?? serializer.serializeAsPipelinesScript()
            pendingScript = bytes
            try url.writeAtomically(bytes, permissions: nil, durability: .atomic)
            pendingScript = nil
        }
    }

    private func serialize(_ target: Destination) throws(RenderingError) {
        let previous = pending?.destination
        try publish()
        let destination: URL
        let archives: PipelineArchives?
        switch target {
        case .file(let url) where previous != url: (destination, archives) = (url, nil)
        case .directory(let folder) where unsaved: (destination, archives) = (try folder.next(), folder)
        default: return
        }
        let serializer = try RenderingError.require(recording.contains(.captureBinaries) ? compiler.pipelineDataSetSerializer : nil, or: .unavailable(.pipelineSerializer))
        let stage = destination.deletingLastPathComponent().appending(component: ".\(UUID().uuidString).metallib")
        do throws(RenderingError) { try RenderingError.archiving(at: destination) { try serializer.serializeAsArchiveAndFlush(url: stage) } } catch {
            try? stage.localPath.unlink()
            throw error
        }
        unsaved = false
        pending = (stage, destination, archives)
        try publish()
    }

    private func publish() throws(RenderingError) {
        switch pending {
        case nil: return
        case (let stage, let destination, let archives)?:
            try RenderingError.archiving(at: destination) { try stage.localPath.rename(to: destination.localPath, options: archives == nil ? [] : .exclusive) }
            pending = nil
            archives?.prune(keeping: destination, limits: cacheLimits)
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
