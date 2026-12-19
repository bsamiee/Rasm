internal import Algorithms
internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportVisibility: Sendable {
    public enum History: Sendable {
        case reset
        case resting(color: any MTLTexture, positions: any MTLTexture, accumulatedSamples: UInt32)
        case moving(color: any MTLTexture, positions: any MTLTexture, camera: ViewportCamera, currentWeight: Float)
    }

    private let occlusion: any MTLComputePipelineState
    private let bilateral: any MTLComputePipelineState
    private let cavity: any MTLComputePipelineState
    private let eyeDome: any MTLComputePipelineState
    private let contact: any MTLComputePipelineState
    private let ghost: any MTLComputePipelineState
    private let historyReset: any MTLComputePipelineState
    private let historyResting: any MTLComputePipelineState
    private let historyMoving: any MTLComputePipelineState
    private let depthBase: any MTLComputePipelineState
    private let depthReduction: any MTLComputePipelineState
    private let reflection: any MTLComputePipelineState

    public static func prepare(using library: PipelineLibrary) async throws(RenderingError) -> Self {
        try await Self(
            occlusion: library.computePipeline(functionName: "viewport_ambient_occlusion", reflection: PipelineLibrary.bindingReflection),
            bilateral: library.computePipeline(functionName: "viewport_occlusion_filter", reflection: PipelineLibrary.bindingReflection),
            cavity: library.computePipeline(functionName: "viewport_cavity_shade", reflection: PipelineLibrary.bindingReflection),
            eyeDome: library.computePipeline(functionName: "viewport_eye_dome_shade", reflection: PipelineLibrary.bindingReflection),
            contact: library.computePipeline(functionName: "viewport_contact_shadow", reflection: PipelineLibrary.bindingReflection),
            ghost: library.computePipeline(functionName: "viewport_occluded_ghost", reflection: PipelineLibrary.bindingReflection),
            historyReset: library.computePipeline(functionName: "viewport_history_resolve", constantValues: [0: .bool(false), 1: .bool(false)], reflection: PipelineLibrary.bindingReflection),
            historyResting: library.computePipeline(functionName: "viewport_history_resolve", constantValues: [0: .bool(true), 1: .bool(true)], reflection: PipelineLibrary.bindingReflection),
            historyMoving: library.computePipeline(functionName: "viewport_history_resolve", constantValues: [0: .bool(false), 1: .bool(true)], reflection: PipelineLibrary.bindingReflection),
            depthBase: library.computePipeline(functionName: "viewport_depth_base", reflection: PipelineLibrary.bindingReflection),
            depthReduction: library.computePipeline(functionName: "viewport_depth_reduction", reflection: PipelineLibrary.bindingReflection),
            reflection: library.computePipeline(functionName: "viewport_ground_reflection", reflection: PipelineLibrary.bindingReflection))
    }

    public func ambientOcclusion(
        _ surface: ViewportSurfaces, camera: ViewportCamera, radius: Float, thickness: Float, strength: Float, sequence: UInt32, filterDistance: Float, filterSharpness: Float, filterStride: Int,
        intermediate: any MTLTexture, to target: any MTLTexture, into graph: inout PassGraph, slices: Int = 2, steps: Int = 6
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let sampling = SIMD4(max(1e-5, radius), max(1e-6, thickness), max(0, strength), Float(min(max(1, slices), 8)))
        let seed = SIMD4(Float(bitPattern: sequence), Float(min(max(1, steps), 16)), 0, 0)
        let measure = try viewportComputePass(
            occlusion, to: intermediate, from: surface.textures, uniforms: .value(OcclusionRecord(camera: camera.uniforms, style: sampling, sampling: seed)), device: device)
        let filter = SIMD4(max(1e-6, filterDistance), max(0.01, filterSharpness), Float(min(max(1, filterStride), 64)), 0)
        let denoise = try viewportComputePass(bilateral, to: target, from: [intermediate] + surface.textures, uniforms: .value(filter), device: device)
        try graph.encode([measure, denoise], label: "viewport_ambient_occlusion")
    }

    public func cavityShade(
        _ surface: ViewportSurfaces, camera: ViewportCamera, color: any MTLTexture, ridgeGain: Float, valleyGain: Float, stride: Int, maximumCavityDepth: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let settings = SIMD4(max(0, ridgeGain), max(0, valleyGain), Float(min(max(1, stride), 64)), max(1e-6, maximumCavityDepth))
        try graph.encode(
            viewportComputePass(cavity, to: target, from: surface.textures + [color], uniforms: .value(ViewStyleRecord(camera: camera.uniforms, style: settings)), device: graph.commandQueue.device),
            label: "viewport_cavity_shade")
    }

    public func eyeDomeShade(
        positions: any MTLTexture, camera: ViewportCamera, color: any MTLTexture, strength: Float, shortRadius: Int, longRadius: Int, longRangeInfluence: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let settings = SIMD4(max(0, strength), Float(min(max(1, shortRadius), 128)), Float(min(max(1, longRadius), 128)), min(max(0, longRangeInfluence), 1))
        try graph.encode(
            viewportComputePass(eyeDome, to: target, from: [positions, color], uniforms: .value(ViewStyleRecord(camera: camera.uniforms, style: settings)), device: graph.commandQueue.device),
            label: "viewport_eye_dome_shade")
    }

    public func contactShadow(
        _ surface: ViewportSurfaces, camera: ViewportCamera, lightDirection: SIMD3<Float>, length: Float, thickness: Float, normalBias: Float, fadeFrom: Float, sequence: UInt32,
        to target: any MTLTexture, into graph: inout PassGraph, steps: Int = 12, depthFade: ClosedRange<Float> = 0.15...0.6
    ) throws(RenderingError) {
        let direction = try viewportDirection(lightDirection)
        let controls = ContactShadowRecord(
            camera: camera.uniforms, light: SIMD4(direction, max(0, normalBias)), style: SIMD4(max(1e-6, length), max(1e-6, thickness), min(max(0, fadeFrom), 0.999), Float(min(max(1, steps), 32))),
            fade: SIMD2(min(max(0, depthFade.lowerBound), 1), min(max(0, depthFade.upperBound), 1)), seed: sequence)
        try graph.encode(viewportComputePass(contact, to: target, from: surface.textures, uniforms: .value(controls), device: graph.commandQueue.device), label: "viewport_contact_shadow")
    }

    public func occludedGhost(
        scene: any MTLTexture, selected: any MTLTexture, camera: ViewportCamera, relativeDepthBias: Float, patternSpacing: Float, dotRadius: Float, outlineWidth: Int, tint: SIMD4<Float>,
        to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let settings = SIMD4(max(0, relativeDepthBias), max(1, patternSpacing), min(max(0, dotRadius), 0.707107), Float(min(max(1, outlineWidth), 64)))
        try graph.encode(
            viewportComputePass(
                ghost, to: target, from: [scene, selected], uniforms: .value(OccludedGhostRecord(camera: camera.uniforms, style: settings, tint: tint)), device: graph.commandQueue.device),
            label: "viewport_occluded_ghost")
    }

    public func resolveHistory(
        color: any MTLTexture, positions: any MTLTexture, camera: ViewportCamera, history: History, disocclusionDistance: Float, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let (pipeline, prior, previousCamera, weight): (any MTLComputePipelineState, [any MTLTexture], ViewportCamera, Float) =
            switch history {
            case .reset: (historyReset, [], camera, 1)
            case .resting(let previous, _, _) where previous.pixelFormat != .rgba32Float: throw RenderingError(.unmet(.pixelFormat(previous.pixelFormat)))
            case .resting where target.pixelFormat != .rgba32Float: throw RenderingError(.unmet(.pixelFormat(target.pixelFormat)))
            case .resting(let previous, let previousPositions, let samples): (historyResting, [previous, previousPositions], camera, 1 / (1 + Float(samples)))
            case .moving(let previous, let previousPositions, let oldCamera, let weight): (historyMoving, [previous, previousPositions], oldCamera, min(max(0, weight), 1))
            }
        let settings = ViewHistoryRecord(previous: previousCamera.clipFromWorld, settings: SIMD4(max(1e-6, disocclusionDistance), weight, 0, 0))
        try graph.encode(
            viewportComputePass(pipeline, to: target, from: [color, positions], uniforms: .value(settings), device: graph.commandQueue.device, optionalScreen: prior), label: "viewport_history_resolve"
        )
    }

    public func buildDepthPyramid(positions: any MTLTexture, camera: ViewportCamera, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: positions.width, height: positions.height, mipmapped: true)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let pyramid = try viewportResource(positions.device.makeTexture(descriptor: descriptor), .texture(width: positions.width, height: positions.height))
        let levels = try (0..<pyramid.mipmapLevelCount).map { index throws(RenderingError) in
            try viewportResource(
                pyramid.makeTextureView(pixelFormat: .r32Float, textureType: .type2D, levels: index..<(index + 1), slices: 0..<1),
                .texture(width: max(1, positions.width >> index), height: max(1, positions.height >> index)))
        }
        graph.residency.retain(pyramid)
        let device = graph.commandQueue.device
        let base = try viewportResource(levels.first, .texture(width: positions.width, height: positions.height))
        let seed = try viewportComputePass(depthBase, to: base, from: [positions], uniforms: .value(camera.uniforms), device: device)
        let reductions = try levels.adjacentPairs().map { source, target throws(RenderingError) in
            try viewportComputePass(depthReduction, to: target, from: [], uniforms: nil, device: device, tables: [source])
        }
        try graph.encode([seed] + reductions, label: "viewport_depth_pyramid")
        return pyramid
    }

    public func groundReflection(
        _ surface: ViewportSurfaces, camera: ViewportCamera, ground: ViewportPlane, depthPyramid: any MTLTexture, colorPyramid: any MTLTexture, maximumDistance: Float, thickness: Float, steps: Int,
        reflectance: Float, planeTolerance: Float, normalBias: Float, roughness: Float, screenEdgeFade: Float, environment: SIMD4<Float>, to target: any MTLTexture, into graph: inout PassGraph,
        minimumNormalAlignment: Float = 0.75, distanceFadeStart: Float = 0.75
    ) throws(RenderingError) {
        let tracing = SIMD4(max(1e-5, maximumDistance), max(1e-6, thickness), Float(min(max(8, steps), 128)), min(max(0, reflectance), 1))
        let controls = SIMD4(max(1e-5, planeTolerance), max(0, normalBias), min(max(0, roughness), 1), min(max(0, screenEdgeFade), 0.5))
        let settings = GroundReflectionRecord(
            camera: camera.uniforms, plane: ground.uniforms, trace: tracing, appearance: controls, environment: environment, normal_alignment: min(max(0, minimumNormalAlignment), 1),
            distance_fade_start: min(max(0, distanceFadeStart), 1))
        try graph.encode(
            viewportComputePass(reflection, to: target, from: surface.textures + [depthPyramid], uniforms: .value(settings), device: graph.commandQueue.device, tables: [colorPyramid]),
            label: "viewport_ground_reflection")
    }
}
