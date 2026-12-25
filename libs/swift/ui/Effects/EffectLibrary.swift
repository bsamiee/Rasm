internal import Concurrency
internal import CoreGraphics
public import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: FunctionConstants = [:])
        case rendering(String)
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: FunctionConstants = [:])
    }

    private enum JumpFlood {}

    public static let bundle = Bundle.module
    internal static let shaderLibrary = ShaderLibrary.bundle(bundle)
    @TaskLocal internal static var prepared: PipelineLibrary?

    private static let families: [any EffectFunction.Type] = [
        CoverageFunction.self, MediaFunction.self, ColorFunction.self, BlurFunction.self, OpticsFunction.self, GlassFunction.self, LiquidFunction.self, FinishFunction.self,
        LightFunction.self, WarpFunction.self, InterfaceFunction.self, InlineFunction.self, BackdropFunction.self, FinishingFunction.self, ProceduralFunction.self
    ]

    // --- [PIPELINES]

    public static func pipelineLibrary(on device: any MTLDevice) throws(RenderingError) -> PipelineLibrary {
        switch prepared {
        case let library? where library.device === device: library
        case .some: throw .init(.unmet(.sameDevice))
        case nil: try Renderer.shared(for: device).pipelineLibrary(bundle: bundle)
        }
    }

    @concurrent public static func prewarm(maxConcurrent: Int, passes: [InlinePass]? = nil) async -> [RenderingError] {
        let shaders = (passes ?? stitchablePasses).compactMap(\.configuration)
        let failures = await shaders.concurrentMap(maxConcurrent: maxConcurrent) { shader, _, usage -> RenderingError? in
            do throws(RenderingError) {
                try RenderingError.checkCancellation()
                try await RenderingError.bridging(as: { .pipelineCompilationFailed(shader.function.name, $0) }) { try await shader.compile(as: usage) }
                return nil
            } catch { return error.reason == .cancelled ? nil : error }
        }
        return failures.compactMap(\.self) + (Task.isCancelled ? [RenderingError(.cancelled)] : [])
    }

    private static var stitchablePasses: [InlinePass] {
        let image = Image(systemName: "square.fill")
        func draws(of family: (some EffectFunction).Type) -> [EffectDraw] { family.allCases.map { function in EffectDraw(function, UInt32.zero) } }
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let mask = ImageTransition.Map.coverage(.image(image))
        let transitions: [ImageTransition] = [
            .linearCrossfade(), .mapWipe(.noise()), .containerMorph(from: bounds.insetBy(dx: 10, dy: 10), to: bounds), .displaceCrossfade(), .crossZoom(), .whipPan(), .pageCurl(), .tileFlip(),
            .panelFold(), .liquidWipe(), .genie(), .crosswarp(), .swirl(), .pixelate(), .radialSweep(), .windDissolve(), .geometricGrid(), .fluidDust(), .mapWipe(mask), .tileFlip(delay: mask),
            .geometricGrid(order: mask)
        ]
        let charts: [any InlineSurfaceEffect] = [
            IsolineBands(interval: 0.1, indexEvery: 5, lineWidth: 1, bandFill: 0.5, low: .blue, high: .red, ink: .black),
            GlyphRevealEffect(glyphs: [.init(span: 0..<12, index: 0)], elapsed: 0.15, stagger: 0.04, duration: 0.25),
            ImageComparisonEffect(candidate: image, mode: .perceptual(tolerance: 0.02, gain: 1, alignmentRadius: 3), ramp: [.blue, .red])
        ]
        let effects =
            charts
            + transitions.flatMap { transition -> [any InlineSurfaceEffect] in
                transition.maskImage == nil ? [transition.frame(at: 0.5), transition.frame(at: 0.5, to: image)] : [transition.frame(at: 0.5)]
            }
        let glyphs = GlyphRevealEffect.groupShader(phase: 0.5, radius: 2, grain: 0, vertical: false)
        let drawn = [EffectDraw.unchanged] + families.flatMap { family in draws(of: family) }
        return [InlinePass.layer(glyphs, maxSampleOffset: .zero)] + drawn.map(\.inline) + effects.map { effect in effect.inlinePass(in: bounds.size, context: .idle, budget: .full) }
    }

    @concurrent internal static func prepare(_ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat) async throws(RenderingError) -> (renderer: Renderer, library: PipelineLibrary?)
    {
        let renderer = try Renderer.shared(for: device)
        switch pipelines.first {
        case nil: return (renderer, nil)
        case .some:
            let library = try renderer.pipelineLibrary(bundle: bundle)
            _ = try await pipelines.concurrentMap(maxConcurrent: device.maximumConcurrentCompilationTaskCount) { pipeline async throws(RenderingError) in
                try RenderingError.checkCancellation()
                switch pipeline {
                case .compute(let function, let constants): _ = try await library.computePipeline(functionName: function, constantValues: constants, reflection: PipelineLibrary.bindingReflection)
                case .rendering(let function): _ = try await renderer.pipelineLibrary().computePipeline(functionName: function, reflection: PipelineLibrary.bindingReflection)
                case .render(let vertex, let fragment, let blend, let constants):
                    _ = try await library.renderPipeline(
                        vertexFunction: vertex, fragmentFunction: fragment, colorPixelFormats: [format], blendModes: [blend], vertexConstants: constants, reflection: PipelineLibrary.bindingReflection)
                }
            }
            return (renderer, library)
        }
    }

    internal static func computePipeline(_ kernel: String, device: any MTLDevice, constants: FunctionConstants = [:]) throws(RenderingError) -> any MTLComputePipelineState {
        try pipelineLibrary(on: device).directComputePipeline(functionName: kernel, constants: constants, reflection: PipelineLibrary.bindingReflection, prepared: prepared != nil)
    }

    internal static func additivePipeline(
        vertex: String, fragment: String, pixelFormat: MTLPixelFormat, device: any MTLDevice, constants: FunctionConstants = [:]
    ) throws(RenderingError) -> any MTLRenderPipelineState {
        try pipelineLibrary(on: device).directRenderPipeline(
            vertex: vertex, fragment: fragment, format: pixelFormat, blend: .additive, vertexConstants: constants, reflection: PipelineLibrary.bindingReflection, prepared: prepared != nil)
    }

    // --- [ENCODING]

    internal static func pass(_ function: String, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = [], constants: FunctionConstants = [:], grid: Pass.Grid? = nil) -> Pass {
        Pass(function, bindings: Pass.bindings(textures, buffers: buffers), library: .bundle(bundle), constants: constants, grid: grid)
    }

    internal static func seed(_ function: String, arguments: any MTLBuffer, record: Int = 0, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = []) -> Pass {
        pass(function, textures: textures, buffers: buffers, grid: .indirect(arguments: arguments, offset: record * MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride))
    }

    internal static func jumpFlood(
        width: Int, height: Int, session: ComputeEffectSession, in graph: borrowing PassGraph, reach: Int? = nil
    ) throws(RenderingError) -> (seedTarget: any MTLTexture, passes: [Pass], field: any MTLTexture) {
        let span = max(width, height)
        let exponent = Int.bitWidth - (min(span, max(1, reach ?? span)) - 1).leadingZeroBitCount
        let steps = exponent == 0 ? [] : (0..<exponent).reversed().map { Int32(1) << $0 } + [1]
        let count = min(steps.count + 1, 2)
        let labels = try session.resources(of: JumpFlood.self, for: (width, height, count), in: graph) { allocator throws(RenderingError) in
            try (0..<count).map { index throws(RenderingError) in try allocator.texture(width: width, height: height, pixelFormat: .rgba16Unorm, label: "Effects.JumpFlood.\(index)") }
        }
        let passes = steps.enumerated().map { index, step in Pass("jump_flood", bindings: Pass.bindings([labels[(index + 1) % 2], labels[index % 2]], buffers: [.value(step)]), library: .rendering) }
        return (labels[0], passes, labels[passes.count % 2])
    }

    internal static func encode(
        _ passes: [Pass], into graph: inout PassGraph, label: String? = nil, retiring seeds: (any MTLBuffer)? = nil, preserving copies: [(from: any MTLTexture, to: any MTLTexture)] = []
    ) throws(RenderingError) {
        let owner = try pipelineLibrary(on: graph.commandQueue.device)
        let trailingCopies = copies.map { Pass.copy(from: $0.from, to: $0.to) }
        let retirements = seeds.map { arguments in
            stride(from: 0, to: arguments.length, by: MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride).map { offset in
                Pass.fill(arguments, range: offset..<(offset + 3 * MemoryLayout<UInt32>.stride), value: 0)
            }
        }
        try graph.encode(passes + trailingCopies + (retirements ?? []), using: owner, preparedOnly: prepared != nil, label: label)
    }
}
