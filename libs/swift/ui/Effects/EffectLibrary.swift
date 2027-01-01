internal import Concurrency
internal import Containers
internal import Encoding
internal import Foundation
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI
internal import Vector

// --- [TYPES] ---------------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: [Int: FunctionConstantValue] = [:])
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: [Int: FunctionConstantValue] = [:])
    }

    public static let bundle = ShaderBundle(.module, digest: shaderInterfaceDigest)
    public static let planLibrary = Pass.Library.bundle(bundle, dependencies: [.imaging, VectorScene.shaders])
    static let shaderLibrary = ShaderLibrary.bundle(bundle.resources)

    // --- [PIPELINES]

    public static func pipelineLibrary(on device: any MTLDevice, using renderer: Renderer? = nil) throws(RenderingError) -> PipelineLibrary {
        try renderer.orShared(for: device).pipelineLibrary(bundle: bundle)
    }

    private struct Compilation: Hashable, Sendable {
        let shader: Shader
        let usage: Shader.UsageType
        let isDraw: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.usage == rhs.usage && lhs.shader.function == rhs.shader.function && lhs.shader.dithersColor == rhs.shader.dithersColor && lhs.isDraw == rhs.isDraw
                && (lhs.isDraw || lhs.shader.arguments == rhs.shader.arguments)
        }

        func hash(into hasher: inout Hasher) {
            hasher.combine(shader.function.name)
            hasher.combine(usage)
        }
    }

    @concurrent public static func prewarm(_ chain: EffectChain, in frame: EffectFrame, on renderer: Renderer? = nil, maxConcurrent: Int? = nil) async -> [RenderingError] {
        let held = frame.with { frame in frame.grids = frame.grids ?? FieldGrids(renderer: renderer) }
        func resolved() -> [(InlinePass, Bool)] {
            EffectResolution(chain, in: held).passes.flatMap { pass in
                switch pass.pass {
                case .draws: pass.steps.map { ($0, true) }
                case .inline: pass.steps.map { ($0, false) }
                case .surface: pass.mask.map { [($0, true)] } ?? []
                }
            }
        }
        let first = resolved()
        await held.grids?.settle()
        return await prewarm(first.allSatisfy(\.0.isSettled) ? first : resolved(), on: renderer, maxConcurrent: maxConcurrent)
    }

    @concurrent public static func prewarm(passes: [InlinePass], maxConcurrent: Int? = nil) async -> [RenderingError] {
        await prewarm(passes.map { ($0, false) }, on: nil, maxConcurrent: maxConcurrent)
    }

    private static func prewarm(_ passes: [(InlinePass, Bool)], on renderer: Renderer?, maxConcurrent: Int?) async -> [RenderingError] {
        let requests = passes.compactMap { pass, isDraw -> Result<Compilation, RenderingError>? in
            let pass = pass.checked()
            return switch (pass, pass.configuration) {
            case (.unsupported(let error), _): .failure(error)
            case (.awaitingField(let name), _): .failure(.unmet(.measuredField(name)))
            case (_, let (shader, _, usage)?): .success(Compilation(shader: shader, usage: usage, isDraw: isDraw))
            case (_, nil): nil
            }
        }
        let capacity = (renderer?.device ?? Renderer.defaultDevice)?.maximumConcurrentCompilationTaskCount ?? ProcessInfo.processInfo.activeProcessorCount
        let programs = Set(requests.lazy.compactMap(\.success))
        let results = await programs.concurrentMap(maxConcurrent: max(1, min(maxConcurrent ?? capacity, capacity))) { program in
            let failure = await RenderingError.failure { () async throws(RenderingError) in
                try RenderingError.checkCancellation()
                try await RenderingError.bridging(as: { Task.isCancelled ? .cancelled : .pipelineCompilationFailed(program.shader.function.name, $0) }) {
                    try await program.shader.compile(as: program.usage)
                }
            }
            return (program, failure)
        }
        let failures = Dictionary(uniqueKeysWithValues: results).compactMapValues(\.self)
        let errors = requests.compactMap { request in request.failure ?? request.success.flatMap { program in failures[program] } }
        return Task.isCancelled ? errors.filter { $0 != .cancelled } + [.cancelled] : errors
    }

    @concurrent static func prepare(_ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat, on supplied: Renderer? = nil) async throws(RenderingError) -> Renderer {
        let renderer = try supplied.orShared(for: device)
        try await pipelines.concurrentForEach(maxConcurrent: max(1, device.maximumConcurrentCompilationTaskCount)) { pipeline async throws(RenderingError) in
            try RenderingError.checkCancellation()
            switch pipeline {
            case .compute(let function, let constants): _ = try await renderer.pipeline(for: ComputeRequest(function, constants: constants), in: planLibrary)
            case .render(let vertex, let fragment, let blend, let constants):
                let request = RenderRequest(.vertex(vertex), fragment: fragment, attachments: [.init(format, blend: blend)], geometryConstants: constants)
                _ = try await renderer.pipeline(for: request, in: planLibrary)
            }
        }
        try RenderingError.checkCancellation()
        try await renderer.flushPipelineArchive()
        return renderer
    }

    static func computePipeline(_ kernel: String, renderer: Renderer, constants: [Int: FunctionConstantValue] = [:]) throws(RenderingError) -> any MTLComputePipelineState {
        let request = ComputeRequest(kernel, constants: constants)
        return try renderer.pipelineLibrary(for: request, in: planLibrary).prepared(request)
    }

    // --- [ENCODING]

    static func pass(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = [], constants: [Int: FunctionConstantValue] = [:], grid: Pass.Grid? = nil) -> Pass {
        Pass(function, bindings: Pass.bindings(textures, buffers: buffers), library: planLibrary, constants: constants, grid: grid)
    }

    static func encode(_ passes: [Pass], into graph: inout PassGraph, label: String? = nil) throws(RenderingError) { try graph.encode(passes, bundle: bundle, label: label) }
}
