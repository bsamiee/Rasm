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
        let functionName: String
    }

    private static let metal4ComputeCache: Mutex<[PipelineCacheKey: any MTLComputePipelineState]> = Mutex([:])

    // --- [PROPERTIES]

    public static let shaderLibrary: ShaderLibrary = interfaceLibraryURL().map(ShaderLibrary.init(url:)) ?? ShaderLibrary.bundle(.module)

    // --- [OPERATIONS]

    public static func interfaceLibraryURL() -> URL? {
        Bundle.module.url(forResource: interfaceLibraryName, withExtension: "metallib")
    }

    public static func makeMetalLibrary(device: any MTLDevice) -> (any MTLLibrary)? {
        interfaceLibraryURL().flatMap { url in try? device.makeLibrary(URL: url) }
    }

    public static func makeMetal4EffectsLibrary(device: any MTLDevice) -> (any MTLLibrary)? {
        try? PipelineLibrary.loadEffectsLibrary(device: device)
    }

    public static func makePipelineLibrary(
        device: any MTLDevice,
        captureBinariesForArchive: Bool = false,
    ) -> PipelineLibrary? {
        try? PipelineLibrary(device: device, captureBinariesForArchive: captureBinariesForArchive)
    }

    internal static func cachedMetal4ComputePipeline(
        functionName: String,
        device: any MTLDevice,
    ) -> (any MTLComputePipelineState)? {
        let key = PipelineCacheKey(deviceID: ObjectIdentifier(device), functionName: functionName)
        return metal4ComputeCache.withLock { cache in
            if let existing = cache[key] {
                return existing
            }
            guard
                let library = makeMetal4EffectsLibrary(device: device),
                let function = library.makeFunction(name: functionName),
                let pipeline = try? device.makeComputePipelineState(function: function)
            else { return nil }
            cache[key] = pipeline
            return pipeline
        }
    }

    internal static func pipelineFailureError(subject: String, functionName: String) -> MetalPipelineError {
        MetalPipelineError(subject: subject, reason: .pipelineCompilationFailed(functionName, NSError(domain: "Effects.Metal4", code: -1)))
    }

    internal static func dispatchCompute<Uniforms: BitwiseCopyable>(
        functionName: String,
        label: String,
        uniforms: Uniforms,
        source: (any MTLTexture)?,
        destination: any MTLTexture,
        into graph: inout PassGraph,
    ) throws(MetalPipelineError) {
        guard let pipeline = cachedMetal4ComputePipeline(functionName: functionName, device: destination.device) else {
            throw pipelineFailureError(subject: label, functionName: functionName)
        }
        let slice = try graph.scratch.allocate(uniforms)
        let table = try graph.argumentTables.acquire(sizes: ArgumentTableSizes(buffers: 1, textures: source == nil ? 1 : 2))
        let writer = ArgumentTableWriter(table: table)
        writer.setTexture(destination, at: 0)
        if let source {
            writer.setTexture(source, at: 1)
        }
        writer.setAddress(slice.gpuAddress, at: 0)
        graph.residency.retain(destination)
        if let source {
            graph.residency.retain(source)
        }
        graph.residency.retain(table: table)
        graph.residency.retain(computePipeline: pipeline)
        try graph.computePass(label: label) { scope in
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
                    (try? await descriptor.shader.compile(as: descriptor.usage)) != nil
                }
            }
            return await group.allSatisfy(\.self)
        }
    }

    public static func prewarmCatalog(library: ShaderLibrary = shaderLibrary) async -> Bool {
        let descriptors = ShaderCatalog.allDescriptors(in: library)
        return await prewarm(descriptors)
    }
}
