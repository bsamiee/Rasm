internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

public struct ViewportVisibility: Sendable {
    public enum History: Sendable {
        case reset
        case resting(color: any MTLTexture, positions: any MTLTexture, accumulatedSamples: UInt32)
    }

    private let occlusion: any MTLComputePipelineState
    private let bilateral: any MTLComputePipelineState
    private let cavity: any MTLComputePipelineState
    private let eyeDome: any MTLComputePipelineState
    private let contact: any MTLComputePipelineState
    private let ghost: any MTLComputePipelineState
    private let accumulation: any MTLComputePipelineState
    private let reflection: any MTLComputePipelineState

    public static func prepare(using library: PipelineLibrary) async throws(RenderingError) -> Self {
        try await Self(
            occlusion: library.computePipeline(functionName: "viewport_ambient_occlusion", reflection: PipelineLibrary.bindingReflection),
            bilateral: library.computePipeline(functionName: "viewport_occlusion_filter", reflection: PipelineLibrary.bindingReflection),
            cavity: library.computePipeline(functionName: "viewport_cavity_shade", reflection: PipelineLibrary.bindingReflection),
            eyeDome: library.computePipeline(functionName: "viewport_eye_dome_shade", reflection: PipelineLibrary.bindingReflection),
            contact: library.computePipeline(functionName: "viewport_contact_shadow", reflection: PipelineLibrary.bindingReflection),
            ghost: library.computePipeline(functionName: "viewport_occluded_ghost", reflection: PipelineLibrary.bindingReflection),
            accumulation: library.computePipeline(functionName: "viewport_history_resolve", reflection: PipelineLibrary.bindingReflection),
            reflection: library.computePipeline(functionName: "viewport_ground_reflection", reflection: PipelineLibrary.bindingReflection))
    }

    public func ambientOcclusion(
        _ surface: ViewportSurfaces, camera: ViewportCamera, radius: Float, thickness: Float, strength: Float, sequence: UInt32, filterDistance: Float, filterSharpness: Float, filterStride: Int,
        intermediate: any MTLTexture, to target: any MTLTexture, into graph: inout PassGraph, slices: Int = 2, steps: Int = 6
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        let parameters = OcclusionParameters(
            radius: max(1e-5, radius), thickness: max(1e-6, thickness), power: max(0, strength), slices: UInt32(min(max(1, slices), 8)), steps: UInt32(min(max(1, steps), 16)), seed: 0, frame: sequence)
        let measure = try viewportComputePass(
            occlusion, to: intermediate, from: surface.textures, uniforms: .value(OcclusionRecord(camera: camera.uniforms, occlusion: parameters)), device: device)
        let filter = OcclusionFilter(smoothing: max(1e-6, filterDistance), normalPower: max(0.01, filterSharpness), stride: UInt32(min(max(1, filterStride), 64)))
        let denoise = try viewportComputePass(bilateral, to: target, from: [intermediate] + surface.textures, uniforms: .value(filter), device: device)
        try graph.encode([measure, denoise], label: "viewport_ambient_occlusion")
    }

    public func cavityShade(
        _ surface: ViewportSurfaces, camera: ViewportCamera, color: any MTLTexture, ridgeGain: Float, valleyGain: Float, stride: Int, maximumCavityDepth: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let settings = CavityRecord(camera: camera.uniforms, ridge: max(0, ridgeGain), valley: max(0, valleyGain), stride: Int32(min(max(1, stride), 64)), reach: max(1e-6, maximumCavityDepth))
        try graph.encode(
            viewportComputePass(cavity, to: target, from: surface.textures + [color], uniforms: .value(settings), device: graph.commandQueue.device),
            label: "viewport_cavity_shade")
    }

    public func eyeDomeShade(
        depth: any MTLTexture, camera: ViewportCamera, color: any MTLTexture, strength: Float, shortRadius: Int, longRadius: Int, longRangeInfluence: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(RenderingError) {
        let settings = EyeDomeRecord(
            camera: camera.uniforms, strength: max(0, strength), nearRadius: Int32(min(max(1, shortRadius), 128)), farRadius: Int32(min(max(1, longRadius), 128)),
            farShare: min(max(0, longRangeInfluence), 1))
        try graph.encode(
            viewportComputePass(eyeDome, to: target, from: [depth, color], uniforms: .value(settings), device: graph.commandQueue.device),
            label: "viewport_eye_dome_shade")
    }

    public func contactShadow(
        _ surface: ViewportSurfaces, camera: ViewportCamera, lightDirection: SIMD3<Float>, length: Float, thickness: Float, normalBias: Float, fadeFrom: Float, sequence: UInt32,
        to target: any MTLTexture, into graph: inout PassGraph, steps: Int = 12, depthFade: ClosedRange<Float> = 0.15...0.6
    ) throws(RenderingError) {
        let direction = try viewportDirection(lightDirection)
        let controls = ContactShadowRecord(
            camera: camera.uniforms, light: direction,
            contact: ContactParameters(
                bias: 0, thickness: max(1e-6, thickness), growth: 1, soft: .init(x: min(max(0, depthFade.lowerBound), 1), y: 1 - min(max(0, depthFade.upperBound), 1)),
                fade: 1 - min(max(0, fadeFrom), 0.999), steps: UInt32(min(max(1, steps), 32))), length: max(1e-6, length), normalBias: max(0, normalBias), seed: sequence)
        try graph.encode(viewportComputePass(contact, to: target, from: surface.textures, uniforms: .value(controls), device: graph.commandQueue.device), label: "viewport_contact_shadow")
    }

    public func occludedGhost(
        scene: any MTLTexture, selected: any MTLTexture, camera: ViewportCamera, relativeDepthBias: Float, patternSpacing: Float, dotRadius: Float, outlineWidth: Int, tint: SIMD4<Float>,
        to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let settings = OccludedGhostRecord(
            camera: camera.uniforms, tint: tint, bias: max(0, relativeDepthBias), spacing: max(1, patternSpacing), dotRadius: min(max(0, dotRadius), Float(0.5).squareRoot()),
            outline: UInt32(min(max(1, outlineWidth), 64)))
        try graph.encode(
            viewportComputePass(
                ghost, to: target, from: [scene, selected], uniforms: .value(settings), device: graph.commandQueue.device),
            label: "viewport_occluded_ghost")
    }

    public func resolveHistory(
        color: any MTLTexture, positions: any MTLTexture, history: History, disocclusionDistance: Float, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        let (prior, weight): ([any MTLTexture], Float) =
            switch history {
            case .reset: ([color, positions], 1)
            case .resting(let previous, _, _) where previous.pixelFormat != .rgba32Float: throw RenderingError(.unmet(.pixelFormat(previous.pixelFormat)))
            case .resting where target.pixelFormat != .rgba32Float: throw RenderingError(.unmet(.pixelFormat(target.pixelFormat)))
            case .resting(let previous, let previousPositions, let samples): ([previous, previousPositions], 1 / (1 + Float(samples)))
            }
        let settings = ViewHistoryRecord(tolerance: max(1e-6, disocclusionDistance), currentWeight: weight)
        try graph.encode(
            viewportComputePass(accumulation, to: target, from: [color, positions] + prior, uniforms: .value(settings), device: graph.commandQueue.device),
            label: "viewport_history_resolve")
    }

    public func buildDepthPyramid(positions: any MTLTexture, camera: ViewportCamera, session: ComputeEffectSession, into graph: inout PassGraph) throws(RenderingError) -> any MTLTexture {
        let pyramid = try session.pyramid(of: Self.self, width: positions.width, height: positions.height, pixelFormat: .r32Float, levels: .max, in: &graph)
        try EffectLibrary.encode(
            ImagePyramid.passes(
                of: positions, into: pyramid.levels, reduction: .minimum, by: (name: "viewport_depth_pyramid", library: .bundle(EffectLibrary.bundle), settings: [.value(camera.uniforms)])), into: &graph,
            label: "viewport_depth_pyramid")
        return pyramid.texture
    }

    public func groundReflection(
        _ surface: ViewportSurfaces, camera: ViewportCamera, ground: ViewportPlane, depthPyramid: any MTLTexture, colorPyramid: any MTLTexture, maximumDistance: Float, thickness: Float, steps: Int,
        reflectance: Float, planeTolerance: Float, normalBias: Float, roughness: Float, screenEdgeFade: Float, environment: SIMD4<Float>, to target: any MTLTexture, into graph: inout PassGraph,
        minimumNormalAlignment: Float = 0.75, distanceFadeStart: Float = 0.75
    ) throws(RenderingError) {
        let settings = GroundReflectionRecord(
            camera: camera.uniforms, plane: ground.uniforms, environment: environment, reach: max(1e-5, maximumDistance), thickness: max(1e-6, thickness),
            steps: Float(min(max(8, steps), 128)), reflectance: min(max(0, reflectance), 1), planeTolerance: max(1e-5, planeTolerance), normalBias: max(0, normalBias),
            roughness: min(max(0, roughness), 1), edgeFade: min(max(0, screenEdgeFade), 0.5), normalAlignment: min(max(0, minimumNormalAlignment), 1),
            distanceFadeStart: min(max(0, distanceFadeStart), 1))
        try graph.encode(
            viewportComputePass(reflection, to: target, from: surface.textures + [depthPyramid], uniforms: .value(settings), device: graph.commandQueue.device, tables: [colorPyramid]),
            label: "viewport_ground_reflection")
    }
}
