internal import Concurrency
internal import CoreGraphics
internal import EffectsLayout
internal import Imaging
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: FunctionConstants = [:])
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: FunctionConstants = [:])
    }

    private enum JumpFlood {}
    private enum Filter<Owner> {}

    public static let bundle = ShaderBundle(.module, digest: shaderInterfaceDigest)
    internal static let shaderLibrary = ShaderLibrary.bundle(bundle.resources)

    private static let families: [any EffectFunction.Type] = [
        CoverageFunction.self, MediaFunction.self, ColorDrawing.Function.self, ColorFunction.self, BlurFunction.self, OpticsFunction.self, GlassFunction.self, LiquidFunction.self, FinishFunction.self,
        LightFunction.self, WarpFunction.self, InterfaceFunction.self, InlineFunction.self, BackdropFunction.self, FinishingFunction.self, ProceduralFunction.self
    ]

    // --- [PIPELINES]

    public static func pipelineLibrary(on device: any MTLDevice) throws(RenderingError) -> PipelineLibrary { try Renderer.shared(for: device).pipelineLibrary(bundle: bundle) }

    @concurrent public static func prewarm(maxConcurrent: Int, passes: [InlinePass]? = nil) async -> [RenderingError] {
        let shaders = (passes ?? stitchablePasses).compactMap(\.configuration)
        let failures = await shaders.concurrentMap(maxConcurrent: maxConcurrent) { shader, _, usage -> RenderingError? in
            do throws(RenderingError) {
                try RenderingError.checkCancellation()
                try await RenderingError.bridging(as: { .pipelineCompilationFailed(shader.function.name, $0) }) { try await shader.compile(as: usage) }
                return nil
            } catch { return error == .cancelled ? nil : error }
        }
        return failures.compactMap(\.self) + (Task.isCancelled ? [RenderingError.cancelled] : [])
    }

    internal static var stitchablePasses: [InlinePass] {
        let image = Image(systemName: "square.fill")
        func draws(of family: (some EffectFunction).Type) -> [EffectDraw] { family.allCases.map { function in EffectDraw(function, UInt32.zero) } }
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let charts: [any InlineSurfaceEffect] = [
            IsolineBands(interval: 0.1, indexEvery: 5, lineWidth: 1, bandFill: 0.5, low: .blue, high: .red, ink: .black),
            GlyphRevealEffect(glyphs: [.init(span: 0..<12, index: 0)], elapsed: 0.15, stagger: 0.04, duration: 0.25),
            ImageComparisonEffect(candidate: image, mode: .perceptual(tolerance: 0.02, gain: 1, alignmentRadius: 3), ramp: [.blue, .red]), ImageTransition.LinearCrossfade().frame(at: 0.5),
            ImageTransition.CrossZoom().frame(at: 0.5), ImageTransition.ContainerMorph(from: bounds, to: bounds).frame(at: 0.5), ImageTransition.Genie().frame(at: 0.5),
            ImageTransition.TileFlip().frame(at: 0.5), ImageTransition.PanelFold().frame(at: 0.5), ImageTransition.PageCurl().frame(at: 0.5)
        ]
        let glyphs = GlyphRevealEffect.groupShader(phase: 0.5, radius: 2, grain: 0, vertical: false)
        let drawn = [EffectDraw.unchanged] + families.flatMap { family in draws(of: family) }
        return [InlinePass.layer(glyphs, maxSampleOffset: .zero)] + drawn.map(\.inline) + charts.map { effect in effect.inlinePass(in: bounds.size, context: .idle, budget: .full) }
    }

    @concurrent internal static func prepare(_ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat) async throws(RenderingError) -> Renderer {
        let renderer = try Renderer.shared(for: device)
        let library = try pipelines.isEmpty ? nil : renderer.pipelineLibrary(bundle: bundle)
        _ = try await pipelines.concurrentMap(maxConcurrent: device.maximumConcurrentCompilationTaskCount) { pipeline async throws(RenderingError) in
            try RenderingError.checkCancellation()
            switch pipeline {
            case .compute(let function, let constants): _ = try await library?.pipeline(for: ComputeRequest(function, constants: constants))
            case .render(let vertex, let fragment, let blend, let constants):
                _ = try await library?.pipeline(for: RenderRequest(.vertex(vertex), fragment: fragment, attachments: [.init(format, blend: blend)], geometryConstants: constants))
            }
        }
        try await renderer.flushPipelineArchive()
        return renderer
    }

    internal static func computePipeline(_ kernel: String, device: any MTLDevice, constants: FunctionConstants = [:]) throws(RenderingError) -> any MTLComputePipelineState {
        try pipelineLibrary(on: device).prepared(ComputeRequest(kernel, constants: constants))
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

    internal static func filter<Owner>(
        _: Owner.Type, source: any MTLTexture, image: (any MTLTexture)? = nil, destination: any MTLTexture, context: EffectContext, session: ComputeEffectSession, into graph: inout PassGraph,
        destinationSpace: PixelColorSpace? = nil, _ passes: (_ input: any MTLTexture, _ output: any MTLTexture, inout PassGraph) throws(RenderingError) -> [Pass]
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source, image].compactMap(\.self))
        let color = context.destination.stored(in: source.pixelFormat)
        let target = (destinationSpace ?? context.destination).stored(in: destination.pixelFormat)
        let (width, height, isEncoded) = (source.width, source.height, color != color.linear)
        let needsEncoding = target != color.linear || !isEncoded && StorageIdentity.overlaps(source, destination)
        let format: MTLPixelFormat = (source.pixelFormat == .rgba32Float || destination.pixelFormat == .rgba32Float) && source.device.supports32BitFloatFiltering ? .rgba32Float : .rgba16Float
        let linear = try session.resources(of: Filter<Owner>.self, for: (width, height, format, isEncoded, needsEncoding), in: graph) { allocator throws(RenderingError) in
            (
                input: isEncoded ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Effects.Light.Source") : nil,
                output: needsEncoding ? try allocator.texture(width: width, height: height, pixelFormat: format, label: "Effects.Light.Filtered") : nil
            )
        }
        let imported = linear.input.map { texture in pass("blur_import_source", textures: [texture, source], buffers: [.value(shader_blur_import(origin: .zero, encoding: color.displayEncoding))]) }
        let presented = linear.output.map { texture in pass("blur_resolve", textures: [destination, texture], buffers: [.value(color.linear.displayEncoding), .value(target.displayEncoding)]) }
        let filtering = try passes(linear.input ?? source, linear.output ?? destination, &graph)
        try encode([imported].compactMap(\.self) + filtering + [presented].compactMap(\.self), into: &graph)
    }

    internal static func encode(_ passes: [Pass], into graph: inout PassGraph, label: String? = nil, retiring seeds: (any MTLBuffer)? = nil) throws(RenderingError) {
        let owner = try pipelineLibrary(on: graph.commandQueue.device)
        let retirements = seeds.map { arguments in
            stride(from: 0, to: arguments.length, by: MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride).map { offset in
                Pass.fill(arguments, range: offset..<(offset + 3 * MemoryLayout<UInt32>.stride), value: 0)
            }
        }
        try graph.encode(passes + (retirements ?? []), using: owner, label: label)
    }
}
