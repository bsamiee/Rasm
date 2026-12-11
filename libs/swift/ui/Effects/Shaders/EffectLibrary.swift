public import Foundation
@unsafe @preconcurrency public import Metal
public import MetalPipeline
public import SwiftUI
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    // --- [CONSTANTS]

    public static let interfaceLibraryName = "InterfaceEffects"
    public static let metal4LibraryName = PipelineLibrary.effectsLibraryName

    // --- [STATE]

    private struct PipelineCacheKey: Hashable {
        let deviceID: ObjectIdentifier
        let libraryName: String
        let functionName: String
    }

    private struct RenderPipelineCacheKey: Hashable {
        let deviceID: ObjectIdentifier
        let libraryName: String
        let vertexFunction: String
        let fragmentFunction: String
        let pixelFormatRawValue: UInt
    }

    private struct LibraryEntry {
        let library: any MTLLibrary
        let functionNames: Set<String>
        let functionsWithConstants: Set<String>
    }

    private struct CompilerState {
        var compilers: [ObjectIdentifier: any MTL4Compiler] = [:]
        var libraries: [PipelineCacheKey: LibraryEntry] = [:]
        var pipelines: [PipelineCacheKey: any MTLComputePipelineState] = [:]
        var renderPipelines: [RenderPipelineCacheKey: any MTLRenderPipelineState] = [:]
        var resourceIDs: [ObjectIdentifier: ResourceID] = [:]
        var nextResourceID: UInt32 = 1
    }

    private static let cache = Mutex(CompilerState())

    // --- [PROPERTIES]

    public static let shaderLibrary: ShaderLibrary = interfaceLibraryURL().map(ShaderLibrary.init(url:)) ?? ShaderLibrary.bundle(.module)

    // --- [OPERATIONS]

    public static func interfaceLibraryURL() -> URL? {
        Bundle.module.url(forResource: interfaceLibraryName, withExtension: "metallib")
    }

    public static func makeMetalLibrary(device: any MTLDevice) throws(MetalPipelineError) -> any MTLLibrary {
        guard let url = interfaceLibraryURL() else {
            throw MetalPipelineError(subject: interfaceLibraryName, reason: .libraryNotFound(interfaceLibraryName))
        }
        do {
            return try device.makeLibrary(URL: url)
        } catch {
            throw MetalPipelineError(subject: interfaceLibraryName, reason: .pipelineCompilationFailed(interfaceLibraryName, error as NSError))
        }
    }

    public static func makeMetal4EffectsLibrary(device: any MTLDevice) throws(MetalPipelineError) -> any MTLLibrary {
        try PipelineLibrary.loadEffectsLibrary(device: device)
    }

    internal static func resourceID(for allocation: any MTLAllocation) -> ResourceID {
        let identifier = ObjectIdentifier(allocation as AnyObject)
        return cache.withLock { state in
            if let existing = state.resourceIDs[identifier] {
                return existing
            }
            let assigned = ResourceID(state.nextResourceID)
            state.nextResourceID &+= 1
            state.resourceIDs[identifier] = assigned
            return assigned
        }
    }

    internal static func cachedComputePipeline(
        functionName: String,
        subject: String,
        device: any MTLDevice,
        libraryName: String = metal4LibraryName,
    ) throws(MetalPipelineError) -> any MTLComputePipelineState {
        let key = PipelineCacheKey(deviceID: ObjectIdentifier(device), libraryName: libraryName, functionName: functionName)
        return try cache.withLock { state throws(MetalPipelineError) in
            if let existing = state.pipelines[key] {
                return existing
            }
            let resolved = try resolvedLibrary(in: &state, device: device, libraryName: libraryName)
            guard resolved.functionNames.contains(functionName) else {
                throw MetalPipelineError(subject: subject, reason: .functionNotFound(functionName))
            }
            let compiler = try resolvedCompiler(in: &state, device: device)
            let pipelineDescriptor = MTL4ComputePipelineDescriptor()
            pipelineDescriptor.label = functionName
            pipelineDescriptor.computeFunctionDescriptor = makeFunctionDescriptor(in: resolved, name: functionName)
            do {
                let pipeline = try compiler.makeComputePipelineState(descriptor: pipelineDescriptor, compilerTaskOptions: nil)
                state.pipelines[key] = pipeline
                return pipeline
            } catch {
                throw MetalPipelineError(subject: subject, reason: .pipelineCompilationFailed(functionName, error as NSError))
            }
        }
    }

    internal static func cachedAdditiveRenderPipeline(
        vertexFunction: String,
        fragmentFunction: String,
        pixelFormat: MTLPixelFormat,
        subject: String,
        device: any MTLDevice,
        libraryName: String = metal4LibraryName,
    ) throws(MetalPipelineError) -> any MTLRenderPipelineState {
        let key = RenderPipelineCacheKey(
            deviceID: ObjectIdentifier(device),
            libraryName: libraryName,
            vertexFunction: vertexFunction,
            fragmentFunction: fragmentFunction,
            pixelFormatRawValue: pixelFormat.rawValue,
        )
        return try cache.withLock { state throws(MetalPipelineError) in
            if let existing = state.renderPipelines[key] {
                return existing
            }
            let resolved = try resolvedLibrary(in: &state, device: device, libraryName: libraryName)
            guard resolved.functionNames.contains(vertexFunction) else {
                throw MetalPipelineError(subject: subject, reason: .functionNotFound(vertexFunction))
            }
            guard resolved.functionNames.contains(fragmentFunction) else {
                throw MetalPipelineError(subject: subject, reason: .functionNotFound(fragmentFunction))
            }
            let compiler = try resolvedCompiler(in: &state, device: device)
            let descriptor = MTL4RenderPipelineDescriptor()
            descriptor.label = "\(vertexFunction)+\(fragmentFunction)"
            descriptor.vertexFunctionDescriptor = makeFunctionDescriptor(in: resolved, name: vertexFunction)
            descriptor.fragmentFunctionDescriptor = makeFunctionDescriptor(in: resolved, name: fragmentFunction)
            if let attachment = descriptor.colorAttachments[0] {
                attachment.pixelFormat = pixelFormat
                attachment.blendingState = .enabled
                attachment.sourceRGBBlendFactor = .one
                attachment.destinationRGBBlendFactor = .one
                attachment.rgbBlendOperation = .add
                attachment.sourceAlphaBlendFactor = .one
                attachment.destinationAlphaBlendFactor = .one
                attachment.alphaBlendOperation = .add
            }
            do {
                let pipeline = try compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: nil)
                state.renderPipelines[key] = pipeline
                return pipeline
            } catch {
                throw MetalPipelineError(subject: subject, reason: .pipelineCompilationFailed(vertexFunction, error as NSError))
            }
        }
    }

    internal static func dispatchCompute<Uniforms: BitwiseCopyable>(
        functionName: String,
        label: String,
        uniforms: Uniforms,
        source: (any MTLTexture)?,
        destination: any MTLTexture,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        let pipeline = try cachedComputePipeline(functionName: functionName, subject: label, device: destination.device)
        let slice = try graph.scratch.allocate(uniforms)
        let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: source == nil ? 1 : 2))
        let writer = ArgumentTableWriter(table: table)
        writer.setTexture(destination, at: 0, residency: &graph.residency)
        if let source {
            writer.setTexture(source, at: 1, residency: &graph.residency)
        }
        writer.setAddress(slice.gpuAddress, at: 0)
        let usages: [PassResourceUsage] =
            [PassResourceUsage(resource: resourceID(for: destination), access: .write(stages: .dispatch))]
            + (source.map { src in [PassResourceUsage(resource: resourceID(for: src), access: .read(stages: .dispatch))] } ?? [])
        try graph.computePass(label: label, usages: usages) { scope in
            scope.setComputePipelineState(pipeline)
            scope.setArgumentTable(table)
            let threadgroup = MTLSize(width: 16, height: 16, depth: 1)
            let threads = MTLSize(width: destination.width, height: destination.height, depth: 1)
            scope.dispatchThreads(threads, threadsPerThreadgroup: threadgroup)
        }
    }

    public static func prewarm(_ descriptors: [(shader: Shader, usage: Shader.UsageType)]) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for descriptor in descriptors {
                group.addTask {
                    do {
                        try await descriptor.shader.compile(as: descriptor.usage)
                        return true
                    } catch {
                        return false
                    }
                }
            }
            return await group.allSatisfy(\.self)
        }
    }

    public static func prewarmCatalog(library: ShaderLibrary = shaderLibrary) async -> Bool {
        await prewarm(ShaderCatalog.allDescriptors(in: library))
    }

    private static func resolvedCompiler(in state: inout CompilerState, device: any MTLDevice) throws(MetalPipelineError) -> any MTL4Compiler {
        let id = ObjectIdentifier(device)
        if let existing = state.compilers[id] {
            return existing
        }
        let descriptor = MTL4CompilerDescriptor()
        descriptor.label = "Effects.MTL4Compiler"
        do {
            let compiler = try device.makeCompiler(descriptor: descriptor)
            state.compilers[id] = compiler
            return compiler
        } catch {
            throw MetalPipelineError(subject: "Effects.MTL4Compiler", reason: .resourceCreationFailed(error.localizedDescription))
        }
    }

    private static func makeFunctionDescriptor(in resolved: LibraryEntry, name: String) -> MTL4FunctionDescriptor {
        let base = MTL4LibraryFunctionDescriptor()
        base.library = resolved.library
        base.name = name
        guard resolved.functionsWithConstants.contains(name) else {
            return base
        }
        let specialized = MTL4SpecializedFunctionDescriptor()
        specialized.functionDescriptor = base
        specialized.constantValues = MTLFunctionConstantValues()
        return specialized
    }

    private static func resolvedLibrary(
        in state: inout CompilerState,
        device: any MTLDevice,
        libraryName: String,
    ) throws(MetalPipelineError) -> LibraryEntry {
        let key = PipelineCacheKey(deviceID: ObjectIdentifier(device), libraryName: libraryName, functionName: "")
        if let existing = state.libraries[key] {
            return existing
        }
        let loaded: any MTLLibrary =
            switch libraryName {
                case interfaceLibraryName: try makeMetalLibrary(device: device)
                default: try makeMetal4EffectsLibrary(device: device)
            }
        let names = Set(loaded.functionNames)
        let specialized = Set(names.filter { name in loaded.makeFunction(name: name)?.functionConstantsDictionary.isEmpty == false })
        let entry = LibraryEntry(library: loaded, functionNames: names, functionsWithConstants: specialized)
        state.libraries[key] = entry
        return entry
    }
}
