internal import Concurrency
internal import Containers
internal import Encoding
public import Foundation
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import Vector

// --- [TYPES] ---------------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: [Int: FunctionConstantValue] = [:])
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: [Int: FunctionConstantValue] = [:])
    }

    public static let bundle = ShaderBundle(.module, digest: shaderInterfaceDigest)
    package static let planLibrary = Pass.Library.bundle(bundle, dependencies: [.imaging, VectorScene.shaders])
    static let shaderLibrary = ShaderLibrary.bundle(bundle.resources)

    // --- [PIPELINES]

    public static func pipelineLibrary(on device: any MTLDevice, using renderer: Renderer? = nil) throws(RenderingError) -> PipelineLibrary {
        try renderer.orShared(for: device).pipelineLibrary(bundle: bundle)
    }

    @concurrent public static func prewarm(
        _ chain: EffectChain, in frame: EffectFrame, on renderer: Renderer? = nil, maxConcurrent: Int = ProcessInfo.processInfo.activeProcessorCount
    ) async -> [RenderingError] {
        let held = frame.with { frame in frame.grids = frame.grids ?? FieldGrids(renderer: renderer) }
        let first = chain.inlinePasses(in: held)
        await held.grids?.settle()
        return await prewarm(passes: first.allSatisfy(\.isSettled) ? first : chain.inlinePasses(in: held), maxConcurrent: maxConcurrent)
    }

    @concurrent public static func prewarm(passes: [InlinePass], maxConcurrent: Int = ProcessInfo.processInfo.activeProcessorCount) async -> [RenderingError] {
        let failures = await passes.concurrentMap(maxConcurrent: maxConcurrent) { pass -> RenderingError? in
            let pass = pass.checked()
            return switch (pass, pass.configuration) {
            case (.unsupported(let error), _): error
            case (.awaitingField(let name), _): .unmet(.measuredField(name))
            case (_, let (shader, _, usage)?):
                await RenderingError.failure { () async throws(RenderingError) in
                    try await RenderingError.bridging(as: { error in Task.isCancelled ? .cancelled : .pipelineCompilationFailed(shader.function.name, error) }) { try await shader.compile(as: usage) }
                }
            case (_, nil): nil
            }
        }
        return failures.compactMap { failure in failure == .cancelled ? nil : failure } + (Task.isCancelled ? [.cancelled] : [])
    }

    @concurrent static func prepare(_ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat, on supplied: Renderer? = nil) async throws(RenderingError) -> Renderer {
        let renderer = try supplied.orShared(for: device)
        try await pipelines.concurrentForEach(maxConcurrent: device.maximumConcurrentCompilationTaskCount) { pipeline async throws(RenderingError) in
            try RenderingError.checkCancellation()
            switch pipeline {
            case .compute(let function, let constants):
                let request = ComputeRequest(function, constants: constants)
                _ = try await renderer.pipelineLibrary(for: request, in: planLibrary).pipeline(for: request)
            case .render(let vertex, let fragment, let blend, let constants):
                let request = RenderRequest(.vertex(vertex), fragment: fragment, attachments: [.init(format, blend: blend)], geometryConstants: constants)
                _ = try await renderer.pipelineLibrary(for: request, in: planLibrary).pipeline(for: request)
            }
        }
        try await renderer.flushPipelineArchive()
        return renderer
    }

    static func computePipeline(_ kernel: String, renderer: Renderer, constants: [Int: FunctionConstantValue] = [:]) throws(RenderingError) -> any MTLComputePipelineState {
        let request = ComputeRequest(kernel, constants: constants)
        return try renderer.pipelineLibrary(for: request, in: planLibrary).prepared(request)
    }

    // --- [ENCODING]

    static func pass(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = [], constants: [Int: FunctionConstantValue] = [:], grid: Pass.Grid? = nil) -> Pass {
        Pass(function, bindings: Pass.bindings(textures, buffers: buffers), library: .bundle(bundle), constants: constants, grid: grid)
    }

    static func encode(_ passes: [Pass], into graph: inout PassGraph, label: String? = nil) throws(RenderingError) { try graph.encode(passes, bundle: bundle, label: label) }
}
