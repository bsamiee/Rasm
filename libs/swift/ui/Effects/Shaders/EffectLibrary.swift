internal import CoreGraphics
internal import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
public import Rendering
internal import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: FunctionConstants = [:])
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: FunctionConstants = [:])
    }

    // --- [STATE]

    internal static let bundle = Bundle.module
    internal static let shaderLibrary = ShaderLibrary.bundle(bundle)
    @TaskLocal internal static var prepared: PipelineLibrary?

    // --- [PIPELINES]

    internal static func stitchableDescriptors(image: Image) -> [(shader: Shader, usage: Shader.UsageType)] {
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let gainMap: FinishingGainMap =
            switch Result(catching: { () throws(FinishingGainMap.MetadataError) in try FinishingGainMap(minimumLogGain: .zero, maximumLogGain: .one, headroom: 1...4) }) {
            case .success(let map): map
            case .failure(let error): preconditionFailure("Invalid prewarm gain map: \(error)")
            }
        let antialiasing = FinishingAntialiasing(encoding: .displayEncoded)
        let engraving = FinishingEngraving(spacing: 3, primaryAngle: .zero, crossAngle: .degrees(60), bend: 0.1, ink: .black, paper: .white)
        let region = SurfaceRegion(bounds.insetBy(dx: 10, dy: 10), radius: 6)
        let paired: [ImageTransition] = [
            .linearCrossfade(), .mapWipe(.noise()), .containerMorph(from: region.frame, to: bounds), .displaceCrossfade(), .crossZoom(), .whipPan(), .pageCurl(), .tileFlip(), .panelFold()
        ]
        let effects: [any InlineSurfaceEffect] =
            [
                BackgroundEffect.colorField(points: [.init(position: SIMD2(0.5, 0.5), color: .blue)], falloff: 4),
                BlurEffect.variableRadius(maxRadius: 8, field: CoverageField(.linear(start: .leading, end: .trailing))), BlurEffect.variableRadius(maxRadius: 8, field: CoverageField(.image(image))),
                FinishingEffect.gainMap(image, gainMap, displayHeadroom: 2), FinishingEffect.lightLeak(.init(color: .yellow)), FinishingEffect.deband(.init()),
                FinishingEffect.edgeAntialias(antialiasing), FinishingEffect.edgeAntialias(antialiasing, protection: image), FinishingEffect.lineEngraving(engraving),
                FinishingEffect.lineEngraving(engraving, relief: .height(image)), FlutedGlassEffect(pitch: 12, depth: 4), MaterialEffect(pattern: .lit()),
                MaterialEffect(pattern: .lit()).masked(by: CoverageField(.image(image))), InterfaceEffect.controlMerge([.init(region)]), InterfaceEffect.mergedContent([region]),
                SurfaceFinishEffect.pointGlare(radius: 24), SurfaceFinishEffect.foil().masked(by: CoverageField(.image(image))),
                InterfaceEffect.pointerLight(.init(at: CGPoint(x: 80, y: 60))), InterfaceEffect.contrastVeil(text: .white), InterfaceEffect.contrastVeil(text: .white, luminance: image),
                InterfaceEffect.spotlight([region]), InterfaceEffect.spotlight([region], source: .layer), InterfaceEffect.selectionAnts(distance: image, range: 16), InterfaceEffect.voiceOrb(.init()),
                InterfaceEffect.pixelLoupe(center: CGPoint(x: 80, y: 60), zoom: 2), InterfaceEffect.liquidLevel(value: 0.5), InterfaceEffect.holdFill(progress: 0.5, press: CGPoint(x: 80, y: 60)),
                InterfaceEffect.scanReveal(progress: 0.5, analysis: image), IsolineBands(interval: 0.1, indexEvery: 5, lineWidth: 1, bandFill: 0.5, low: .blue, high: .red, ink: .black),
                GlyphRevealEffect(glyphs: [.init(span: 0..<12, index: 0)], elapsed: 0.15, stagger: 0.04, duration: 0.25), RadialGaugeEffect(value: 0.4, range: 0...1, width: 6, ramp: [.white]),
                ImageComparisonEffect(candidate: image, mode: .perceptual(tolerance: 0.02, gain: 1, alignmentRadius: 3), ramp: [.blue, .red])
            ] + paired.flatMap { transition in [transition.frame(at: 0.5), transition.frame(at: 0.5, to: image)] }
        return EffectShaderID.allCases.map { ($0.zeroed, $0.traits.usage) } + [(GlyphRevealEffect.groupShader(phase: 0.5, radius: 2, grain: 0, vertical: false), .layerEffect)]
            + effects.map { effect in
                let native = effect.inlinePass(in: bounds.size, context: .idle, budget: .full).configuration
                return (native.shader, native.usage)
            }
    }

    public static func prewarm() async -> [MetalPipelineError] {
        await withTaskGroup(of: MetalPipelineError?.self) { group in
            stitchableDescriptors(image: Image(systemName: "square.fill")).forEach { shader, usage in
                group.addTask {
                    switch await Result(catching: { try await shader.compile(as: usage) }) {
                    case .failure(let error):
                        let name = shader.function.name
                        return MetalPipelineError(subject: name, reason: .pipelineCompilationFailed(error as NSError))
                    case .success: return nil
                    }
                }
            }
            return await group.compactMap(\.self).reduce(into: []) { failures, failure in failures.append(failure) }
        }
    }

    @concurrent internal static func prepare(
        _ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat
    ) async throws(MetalPipelineError) -> (renderer: Renderer, library: PipelineLibrary?) {
        let renderer = try Renderer.shared(for: device)
        switch pipelines.first {
        case nil: return (renderer, nil)
        case .some:
            let library = try renderer.pipelineLibrary()
            let failure = await withTaskGroup(of: MetalPipelineError?.self) { group in
                pipelines.forEach { pipeline in
                    _ = group.addTaskUnlessCancelled {
                        do throws(MetalPipelineError) {
                            switch pipeline {
                            case .compute(let function, let constants): _ = try await library.computePipeline(functionName: function, constantValues: constants)
                            case .render(let vertex, let fragment, let blend, let constants):
                                _ = try await library.renderPipeline(vertexFunction: vertex, fragmentFunction: fragment, colorPixelFormats: [format], blendModes: [blend], vertexConstants: constants)
                            }
                            return nil
                        } catch { return error }
                    }
                }
                return await group.compactMap(\.self).first { _ in true }
            }
            switch failure {
            case let failure?: throw failure
            case nil: return (renderer, library)
            }
        }
    }

    internal static func computePipeline(_ kernel: String, device: any MTLDevice, constants: FunctionConstants = [:]) throws(MetalPipelineError) -> any MTLComputePipelineState {
        let owner = try pipelineLibrary(on: device)
        return try owner.directComputePipeline(functionName: kernel, constants: constants, prepared: prepared != nil)
    }

    internal static func additivePipeline(
        vertex: String, fragment: String, pixelFormat: MTLPixelFormat, device: any MTLDevice, constants: FunctionConstants = [:]
    ) throws(MetalPipelineError) -> any MTLRenderPipelineState {
        let owner = try pipelineLibrary(on: device)
        return try owner.directRenderPipeline(vertex: vertex, fragment: fragment, format: pixelFormat, blend: .additive, vertexConstants: constants, prepared: prepared != nil)
    }

    private static func pipelineLibrary(on device: any MTLDevice) throws(MetalPipelineError) -> PipelineLibrary {
        switch prepared {
        case let library? where library.device === device: library
        case .some: throw .init(subject: "EffectLibrary", reason: .invalidPassUsage("The surface pipeline belongs to another Metal device"))
        case nil: try Renderer.shared(for: device).pipelineLibrary()
        }
    }

    // --- [DISPATCH]

    internal static func dispatchCompute(
        label: String, uniforms: some BitwiseCopyable, steps: [(kernel: String, source: (any MTLTexture)?, destination: any MTLTexture)], into graph: inout PassGraph,
        constants: FunctionConstants = [:]
    ) throws(MetalPipelineError) {
        let buffer = try graph.scratch.allocate(uniforms).binding
        let dispatches = steps.map { step in ProceduralDispatch(step.kernel, output: step.destination, inputs: [step.source].compactMap(\.self), buffers: [buffer]) }
        try ProceduralDispatch.encode(dispatches, into: &graph, label: label, constants: constants)
    }
}
