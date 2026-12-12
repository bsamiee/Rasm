internal import Algorithms
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [MODELS] --------------------------------------------------------------------------

public struct ViewportVisibility: Sendable {
    public enum History: Sendable {
        case reset
        case resting(color: any MTLTexture, positions: any MTLTexture, accumulatedSamples: UInt32)
        case moving(color: any MTLTexture, positions: any MTLTexture, camera: ViewportCamera, currentWeight: Float)
    }

    private let occlusion: ViewportDispatch
    private let bilateral: ViewportDispatch
    private let cavity: ViewportDispatch
    private let eyeDome: ViewportDispatch
    private let contact: ViewportDispatch
    private let ghost: ViewportDispatch
    private let historyReset: ViewportDispatch
    private let historyResting: ViewportDispatch
    private let historyMoving: ViewportDispatch
    private let depthBase: ViewportDispatch
    private let depthReduction: ViewportDispatch
    private let reflection: ViewportDispatch

    public static func prepare(using library: PipelineLibrary) async throws(DomainError<MetalPipelineReason>) -> Self {
        try await Self(
            occlusion: ViewportDispatch("viewport_ambient_occlusion", using: library), bilateral: ViewportDispatch("viewport_occlusion_filter", using: library),
            cavity: ViewportDispatch("viewport_cavity_shade", using: library), eyeDome: ViewportDispatch("viewport_eye_dome_shade", using: library),
            contact: ViewportDispatch("viewport_contact_shadow", using: library), ghost: ViewportDispatch("viewport_occluded_ghost", using: library),
            historyReset: ViewportDispatch("viewport_history_resolve", using: library, constants: [0: .bool(false), 1: .bool(false)]),
            historyResting: ViewportDispatch("viewport_history_resolve", using: library, constants: [0: .bool(true), 1: .bool(true)]),
            historyMoving: ViewportDispatch("viewport_history_resolve", using: library, constants: [0: .bool(false), 1: .bool(true)]),
            depthBase: ViewportDispatch("viewport_depth_base", using: library), depthReduction: ViewportDispatch("viewport_depth_reduction", using: library),
            reflection: ViewportDispatch("viewport_ground_reflection", using: library))
    }

    public func ambientOcclusion(
        _ surface: ViewportSurfaces, camera: ViewportCamera, radius: Float, thickness: Float, strength: Float, sequence: UInt32, filterDistance: Float, filterSharpness: Float, filterStride: Int,
        intermediate: any MTLTexture, to target: any MTLTexture, into graph: inout PassGraph, slices: Int = 2, steps: Int = 6
    ) throws(DomainError<MetalPipelineReason>) {
        try ViewportDispatch.validate(target: target, inputs: [intermediate] + surface.textures, label: bilateral.label, device: graph.commandQueue.device, usage: .shaderWrite)
        let sampling = SIMD4(max(1e-5, radius), max(1e-6, thickness), max(0, strength), Float(min(max(1, slices), 8)))
        let seed = SIMD4(Float(bitPattern: sequence), Float(min(max(1, steps), 16)), 0, 0)
        try occlusion.encode(to: intermediate, from: surface.textures, uniforms: camera.uniforms + [sampling, seed], into: &graph)
        let filter = SIMD4(max(1e-6, filterDistance), max(0.01, filterSharpness), Float(min(max(1, filterStride), 64)), 0)
        try bilateral.encode(to: target, from: [intermediate] + surface.textures, uniforms: [filter], into: &graph)
    }

    public func cavityShade(
        _ surface: ViewportSurfaces, camera: ViewportCamera, color: any MTLTexture, ridgeGain: Float, valleyGain: Float, stride: Int, maximumCavityDepth: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let settings = SIMD4(max(0, ridgeGain), max(0, valleyGain), Float(min(max(1, stride), 64)), max(1e-6, maximumCavityDepth))
        try cavity.encode(to: target, from: surface.textures + [color], uniforms: camera.uniforms + [settings], into: &graph)
    }

    public func eyeDomeShade(
        positions: any MTLTexture, camera: ViewportCamera, color: any MTLTexture, strength: Float, shortRadius: Int, longRadius: Int, longRangeInfluence: Float, to target: any MTLTexture,
        into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let settings = SIMD4(max(0, strength), Float(min(max(1, shortRadius), 128)), Float(min(max(1, longRadius), 128)), min(max(0, longRangeInfluence), 1))
        try eyeDome.encode(to: target, from: [positions, color], uniforms: camera.uniforms + [settings], into: &graph)
    }

    public func contactShadow(
        _ surface: ViewportSurfaces, camera: ViewportCamera, lightDirection: SIMD3<Float>, length: Float, thickness: Float, normalBias: Float, fadeFrom: Float, sequence: UInt32,
        to target: any MTLTexture, into graph: inout PassGraph, steps: Int = 12
    ) throws(DomainError<MetalPipelineReason>) {
        let direction = try viewportDirection(lightDirection, label: contact.label)
        let controls: [SIMD4<Float>] = [
            SIMD4(direction, max(0, normalBias)), SIMD4(max(1e-6, length), max(1e-6, thickness), min(max(0, fadeFrom), 0.999), Float(min(max(1, steps), 32))),
            SIMD4(Float(bitPattern: sequence), 0, 0, 0)
        ]
        try contact.encode(to: target, from: surface.textures, uniforms: camera.uniforms + controls, into: &graph)
    }

    public func occludedGhost(
        scene: any MTLTexture, selected: any MTLTexture, camera: ViewportCamera, relativeDepthBias: Float, patternSpacing: Float, dotRadius: Float, outlineWidth: Int, tint: SIMD4<Float>,
        to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let settings = SIMD4(max(0, relativeDepthBias), max(1, patternSpacing), min(max(0, dotRadius), 0.707107), Float(min(max(1, outlineWidth), 64)))
        try ghost.encode(to: target, from: [scene, selected], uniforms: camera.uniforms + [settings, tint], into: &graph)
    }

    public func resolveHistory(
        color: any MTLTexture, positions: any MTLTexture, camera: ViewportCamera, history: History, disocclusionDistance: Float, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let (dispatch, prior, previousCamera, weight): (ViewportDispatch, [(any MTLTexture)?], ViewportCamera, Float) =
            switch history {
            case .reset: (historyReset, [], camera, 1)
            case .resting(let previous, let previousPositions, let samples): (historyResting, [previous, previousPositions], camera, 1 / (1 + Float(samples)))
            case .moving(let previous, let previousPositions, let oldCamera, let weight): (historyMoving, [previous, previousPositions], oldCamera, min(max(0, weight), 1))
            }
        let _: Void =
            switch history {
            case .resting(let previous, _, _) where previous.pixelFormat != .rgba32Float || target.pixelFormat != .rgba32Float:
                throw .init(subject: dispatch.label, reason: .invalidPassUsage("Running history means require RGBA32Float history and destination textures"))
            default: ()
            }
        let previousProjection = Array(previousCamera.uniforms.prefix(4))
        let settings = camera.uniforms + previousProjection + [SIMD4(max(1e-6, disocclusionDistance), weight, 0, 0)]
        try dispatch.encode(to: target, from: [color, positions], uniforms: settings, into: &graph, optionalScreen: prior)
    }

    public func buildDepthPyramid(positions: any MTLTexture, camera: ViewportCamera, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .r32Float, width: positions.width, height: positions.height, mipmapped: true)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let pyramid = try viewportResource(positions.device.makeTexture(descriptor: descriptor), label: "Viewport.DepthPyramid")
        let levels = try (0..<pyramid.mipmapLevelCount).map { index throws(DomainError<MetalPipelineReason>) in
            try viewportResource(pyramid.makeTextureView(pixelFormat: .r32Float, textureType: .type2D, levels: index..<(index + 1), slices: 0..<1), label: "Viewport.DepthPyramid.Level")
        }
        graph.residency.retain(pyramid)
        let base = try viewportResource(levels.first, label: "Viewport.DepthPyramid.Base")
        try depthBase.encode(to: base, from: [positions], uniforms: camera.uniforms, into: &graph)
        for (source, target) in levels.adjacentPairs() { try depthReduction.encode(to: target, from: [], uniforms: [], into: &graph, tables: [source]) }
        return pyramid
    }

    public func groundReflection(
        _ surface: ViewportSurfaces, camera: ViewportCamera, ground: ViewportPlane, depthPyramid: any MTLTexture, colorPyramid: any MTLTexture, maximumDistance: Float, thickness: Float, steps: Int,
        reflectance: Float, planeTolerance: Float, normalBias: Float, roughness: Float, screenEdgeFade: Float, environment: SIMD4<Float>, to target: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let tracing = SIMD4(max(1e-5, maximumDistance), max(1e-6, thickness), Float(min(max(8, steps), 128)), min(max(0, reflectance), 1))
        let controls = SIMD4(max(1e-5, planeTolerance), max(0, normalBias), min(max(0, roughness), 1), min(max(1e-6, screenEdgeFade), 0.5))
        let settings = camera.uniforms + ground.uniforms + [tracing, controls, environment]
        try reflection.encode(to: target, from: surface.textures + [depthPyramid], uniforms: settings, into: &graph, tables: [colorPyramid])
    }
}
