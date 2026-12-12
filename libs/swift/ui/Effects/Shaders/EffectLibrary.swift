public import Errors
internal import Foundation
@unsafe @preconcurrency internal import Metal
public import MetalPipeline
internal import SwiftUI
internal import Synchronization

// --- [SERVICES] ------------------------------------------------------------------------

public enum EffectLibrary {
    private struct PipelineKey: Hashable {
        let device: ObjectIdentifier
        let kernels: [EffectKernel]
        let constants: FunctionConstants
        let pixelFormat: MTLPixelFormat
    }

    // --- [STATE]

    internal static let interfaceLibraryURL = Bundle.module.url(forResource: "InterfaceEffects", withExtension: "metallib")
    internal static let shaderLibrary = interfaceLibraryURL.map(ShaderLibrary.init(url:)) ?? .bundle(.module)
    private static let compilers = Mutex<[ObjectIdentifier: (library: any MTLLibrary, compiler: any MTL4Compiler)]>([:])
    private static let computePipelines = Mutex<[PipelineKey: any MTLComputePipelineState]>([:])
    private static let renderPipelines = Mutex<[PipelineKey: any MTLRenderPipelineState]>([:])

    // --- [PIPELINES]

    public static func prewarm() async -> [DomainError<MetalPipelineReason>] {
        await withTaskGroup(of: DomainError<MetalPipelineReason>?.self) { group in
            EffectShaderID.allCases.forEach { id in
                group.addTask {
                    switch await Result(catching: { try await id.zeroed.compile(as: id.traits.usage) }) {
                    case .failure(let error): DomainError(subject: id.rawValue, reason: .pipelineCompilationFailed(id.rawValue, error as NSError))
                    case .success: nil
                    }
                }
            }
            return await group.compactMap(\.self).reduce(into: []) { failures, failure in failures.append(failure) }
        }
    }

    internal static func computePipeline(
        _ kernel: EffectKernel, constants: FunctionConstants = [:], device: any MTLDevice
    ) throws(DomainError<MetalPipelineReason>) -> any MTLComputePipelineState {
        try pipeline([kernel], constants: constants, device: device, in: computePipelines) { compiler, functions in
            let descriptor = MTL4ComputePipelineDescriptor()
            descriptor.label = kernel.rawValue
            descriptor.computeFunctionDescriptor = functions[0]
            return try compiler.makeComputePipelineState(descriptor: descriptor, compilerTaskOptions: nil)
        }
    }

    internal static func additivePipeline(
        vertex: EffectKernel, fragment: EffectKernel, constants: FunctionConstants = [:], pixelFormat: MTLPixelFormat, device: any MTLDevice
    ) throws(DomainError<MetalPipelineReason>) -> any MTLRenderPipelineState {
        try pipeline([vertex, fragment], constants: constants, pixelFormat: pixelFormat, device: device, in: renderPipelines) { compiler, functions in
            let descriptor = MTL4RenderPipelineDescriptor()
            descriptor.label = "\(vertex.rawValue)+\(fragment.rawValue)"
            descriptor.vertexFunctionDescriptor = functions[0]
            descriptor.fragmentFunctionDescriptor = functions[1]
            descriptor.colorAttachments[0].pixelFormat = pixelFormat
            PipelineBlendMode.additive.apply(to: descriptor.colorAttachments[0])
            return try compiler.makeRenderPipelineState(descriptor: descriptor, compilerTaskOptions: nil)
        }
    }

    private static func pipeline<State: Sendable>(
        _ kernels: [EffectKernel], constants: FunctionConstants, pixelFormat: MTLPixelFormat = .invalid, device: any MTLDevice, in states: borrowing Mutex<[PipelineKey: State]>,
        compile: (any MTL4Compiler, [MTL4FunctionDescriptor]) throws -> State
    ) throws(DomainError<MetalPipelineReason>) -> State {
        let key = PipelineKey(device: ObjectIdentifier(device), kernels: kernels, constants: constants, pixelFormat: pixelFormat)
        return try states.value(for: key) { () throws(DomainError<MetalPipelineReason>) in
            let (library, compiler) = try compilers.value(for: key.device) { () throws(DomainError<MetalPipelineReason>) in
                let library = try PipelineLibrary.loadEffectsLibrary(device: device)
                let compiler = try DomainError<MetalPipelineReason>.catching(subject: "Effects.MTL4Compiler", as: { (error: any Error) in .resourceCreationFailed(error.localizedDescription) }) {
                    try device.makeCompiler(descriptor: MTL4CompilerDescriptor())
                }
                return (library, compiler)
            }
            let functions = try kernels.map { kernel throws(DomainError<MetalPipelineReason>) -> MTL4FunctionDescriptor in
                let function = MTL4LibraryFunctionDescriptor()
                function.library = library
                function.name = kernel.rawValue
                let specialized = MTL4SpecializedFunctionDescriptor()
                specialized.functionDescriptor = function
                specialized.constantValues = constants.makeMTLFunctionConstantValues()
                return switch library.makeFunction(name: kernel.rawValue) {
                case .some: specialized
                case nil: throw .init(subject: kernel.rawValue, reason: .functionNotFound(kernel.rawValue))
                }
            }
            let name = kernels.map(\.rawValue).joined(separator: "+")
            return try DomainError<MetalPipelineReason>.catching(subject: name, as: { (error: any Error) in .pipelineCompilationFailed(name, error as NSError) }) { try compile(compiler, functions) }
        }
    }

    // --- [DISPATCH]

    internal static func dispatchCompute(
        label: String, uniforms: some BitwiseCopyable, steps: [(kernel: EffectKernel, source: (any MTLTexture)?, destination: any MTLTexture)], into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let address = try graph.scratch.allocate(uniforms).gpuAddress
        let dispatches = try steps.map { step throws(DomainError<MetalPipelineReason>) in
            (
                pipeline: try computePipeline(step.kernel, device: step.destination.device),
                table: try graph.argumentTable(buffers: [.address(address)], textures: [step.destination] + [step.source].compactMap(\.self)),
                threads: MTLSize(width: step.destination.width, height: step.destination.height, depth: 1)
            )
        }
        let usages =
            steps.map { step in PassResourceUsage(resource: ResourceID(step.destination), access: .write(stages: .dispatch)) }
            + steps.compactMap(\.source).map { source in PassResourceUsage(resource: ResourceID(source), access: .read(stages: .dispatch)) }
        try graph.computePass(label: label, usages: usages) { scope in
            scope.barrier(afterQueueStages: .dispatch, beforeStages: .dispatch)
            dispatches.forEach { pipeline, table, threads in
                let width = pipeline.threadExecutionWidth
                scope.setComputePipelineState(pipeline)
                scope.setArgumentTable(table)
                scope.dispatchThreads(threads, threadsPerThreadgroup: MTLSize(width: width, height: pipeline.maxTotalThreadsPerThreadgroup / width, depth: 1))
                scope.barrier(afterEncoderStages: .dispatch, beforeEncoderStages: .dispatch)
            }
        }
    }
}

extension Mutex {
    fileprivate borrowing func value<Key: Hashable & Sendable, Stored: Sendable, Failure: Error>(
        for key: Key, make: () throws(Failure) -> Stored
    ) throws(Failure) -> Stored where Value == [Key: Stored] {
        switch withLock({ entries in entries[key] }) {
        case let stored?: stored
        case nil: insert(try make(), for: key)
        }
    }

    private borrowing func insert<Key: Hashable & Sendable, Stored: Sendable>(_ made: Stored, for key: Key) -> Stored where Value == [Key: Stored] {
        withLock { entries in
            entries.merge([key: made]) { stored, _ in stored }
            return entries[key] ?? made
        }
    }
}
