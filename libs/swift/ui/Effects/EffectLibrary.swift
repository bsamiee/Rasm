internal import CoreGraphics
public import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SwiftUI

// --- [SERVICES] ------------------------------------------------------------------------

public enum EffectLibrary: Sendable {
    public enum Pipeline: Hashable, Sendable {
        case compute(String, constants: FunctionConstants = [:])
        case render(vertex: String, fragment: String, blend: PipelineBlendMode = .disabled, vertexConstants: FunctionConstants = [:])
    }

    // --- [STATE]

    public static let bundle = Bundle.module
    internal static let shaderLibrary = ShaderLibrary.bundle(bundle)
    @TaskLocal internal static var prepared: PipelineLibrary?

    // --- [PIPELINES]

    public static func pipelineLibrary(on device: any MTLDevice) throws(RenderingError) -> PipelineLibrary {
        switch prepared {
        case let library? where library.device === device: library
        case .some: throw .init(.unmet(.sameDevice))
        case nil: try Renderer.shared(for: device).pipelineLibrary(bundle: bundle)
        }
    }

    private static let families: [any EffectFunction.Type] = [
        MediaFunction.self, ColorFunction.self, MaterialFunction.self, BlurFunction.self, OpticsFunction.self, GlassFunction.self, LiquidFunction.self, FinishFunction.self, LightFunction.self,
        WarpFunction.self, InterfaceFunction.self, BackdropFunction.self, FinishingFunction.self, ProceduralFunction.self, ShaderTransition.Single.self
    ]

    internal static func stitchableDescriptors(image: Image) -> [(shader: Shader, usage: Shader.UsageType)] {
        func draws(of family: (some EffectFunction).Type) -> [InlinePass] { family.allCases.map { function in EffectDraw(function, UInt32.zero, image: function.readsImage ? image : nil).inline } }
        let bounds = CGRect(x: 0, y: 0, width: 160, height: 120)
        let transitions: [ImageTransition] = [
            .linearCrossfade(), .mapWipe(.noise()), .containerMorph(from: bounds.insetBy(dx: 10, dy: 10), to: bounds), .displaceCrossfade(), .crossZoom(), .whipPan(), .pageCurl(), .tileFlip(),
            .panelFold()
        ]
        let charts: [any InlineSurfaceEffect] = [
            IsolineBands(interval: 0.1, indexEvery: 5, lineWidth: 1, bandFill: 0.5, low: .blue, high: .red, ink: .black),
            GlyphRevealEffect(glyphs: [.init(span: 0..<12, index: 0)], elapsed: 0.15, stagger: 0.04, duration: 0.25), RadialGaugeEffect(value: 0.4, range: 0...1, width: 6, ramp: [.white]),
            ImageComparisonEffect(candidate: image, mode: .perceptual(tolerance: 0.02, gain: 1, alignmentRadius: 3), ramp: [.blue, .red])
        ]
        let effects = charts + transitions.flatMap { transition in [transition.frame(at: 0.5), transition.frame(at: 0.5, to: image)] }
        let passes = [EffectDraw.unchanged.inline] + families.flatMap { family in draws(of: family) } + effects.map { effect in effect.inlinePass(in: bounds.size, context: .idle, budget: .full) }
        return passes.map { pass in (pass.configuration.shader, pass.configuration.usage) } + [(GlyphRevealEffect.groupShader(phase: 0.5, radius: 2, grain: 0, vertical: false), .layerEffect)]
    }

    public static func prewarm() async -> [RenderingError] {
        await withTaskGroup(of: RenderingError?.self) { group in
            stitchableDescriptors(image: Image(systemName: "square.fill")).forEach { shader, usage in
                group.addTask {
                    let compiled = await Result { () async throws(RenderingError) in
                        try await RenderingError.bridging(as: { error in .pipelineCompilationFailed(shader.function.name, error) }) { try await shader.compile(as: usage) }
                    }
                    return switch compiled {
                    case .failure(let error): error
                    case .success: nil
                    }
                }
            }
            return await group.compactMap(\.self).reduce(into: []) { failures, failure in failures.append(failure) }
        }
    }

    @concurrent internal static func prepare(_ pipelines: Set<Pipeline>, device: any MTLDevice, format: MTLPixelFormat) async throws(RenderingError) -> (renderer: Renderer, library: PipelineLibrary?)
    {
        let renderer = try Renderer.shared(for: device)
        switch pipelines.first {
        case nil: return (renderer, nil)
        case .some:
            let library = try renderer.pipelineLibrary(bundle: bundle)
            let failure = await withTaskGroup(of: RenderingError?.self) { group in
                pipelines.forEach { pipeline in
                    _ = group.addTaskUnlessCancelled {
                        do throws(RenderingError) {
                            switch pipeline {
                            case .compute(let function, let constants):
                                _ = try await library.computePipeline(functionName: function, constantValues: constants, reflection: PipelineLibrary.bindingReflection)
                            case .render(let vertex, let fragment, let blend, let constants):
                                _ = try await library.renderPipeline(
                                    vertexFunction: vertex, fragmentFunction: fragment, colorPixelFormats: [format], blendModes: [blend], vertexConstants: constants,
                                    reflection: PipelineLibrary.bindingReflection)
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
        let textureBindings = textures.enumerated().map { index, texture in (Pass.Binding.texture(index), texture.map(Pass.Argument.texture) ?? .optionalTexture(nil)) }
        let bufferBindings = buffers.enumerated().map { index, argument in (Pass.Binding.buffer(index), argument) }
        return Pass(function, bindings: Dictionary(uniqueKeysWithValues: textureBindings + bufferBindings), library: .bundle(bundle), constants: constants, grid: grid)
    }

    internal static func seed(_ function: String, arguments: any MTLBuffer, record: Int = 0, textures: [(any MTLTexture)?] = [], buffers: [Pass.Argument] = []) -> Pass {
        pass(function, textures: textures, buffers: buffers, grid: .indirect(arguments: arguments, offset: record * MemoryLayout<MTLDispatchThreadsIndirectArguments>.stride))
    }

    private enum JumpFlood {}

    internal static func jumpFlood(
        width: Int, height: Int, session: ComputeEffectSession, in graph: borrowing PassGraph
    ) throws(RenderingError) -> (seedTarget: any MTLTexture, passes: [Pass], field: any MTLTexture) {
        let exponent = Int.bitWidth - (max(width, height) - 1).leadingZeroBitCount
        let count = exponent == 0 ? 0 : exponent + 1
        let labels = try session.resources(of: JumpFlood.self, for: (width, height), in: graph) { () throws(RenderingError) in
            try (0..<min(count + 1, 2)).map { index throws(RenderingError) in try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Sint, label: "Effects.JumpFlood.\(index)") }
        }
        let passes = (0..<count).map { index in
            let step = Int32(1) << max(0, exponent - index - 1)
            return pass("field_jump_flood", textures: [labels[(index + 1) % 2], labels[index % 2]], buffers: [.value(step)])
        }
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
