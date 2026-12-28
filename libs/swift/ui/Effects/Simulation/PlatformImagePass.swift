internal import Darwin
internal import EffectsLayout
public import Imaging
@unsafe @preconcurrency public import Metal
internal import ReconstructionLayout
public import Rendering
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum PlatformImagePass: Sendable {
    private struct BounceHistory: Sendable {
        let mean: TextureExchange
        let state: TextureExchange
        let distance: TextureExchange
        let sample: any MTLTexture
        let seeds: any MTLBuffer
    }

    public static func imagePyramid(
        source: any MTLTexture, levels: Int = .max, session: ComputeEffectSession, into graph: inout PassGraph, reduction: PyramidReduction = .average, pixelFormat: MTLPixelFormat = .rgba16Float
    ) throws(RenderingError) -> any MTLTexture {
        let pyramid = try session.pyramid(of: Self.self, width: source.width, height: source.height, pixelFormat: pixelFormat, levels: levels, in: graph)
        try EffectLibrary.encode(try ImagePyramid.passes(of: source, into: pyramid.levels, reduction: reduction), into: &graph)
        return pyramid.texture
    }

    public static func frameInputs(
        depth: any MTLTexture, objectIDs: any MTLTexture, motion: any MTLTexture, reactive: any MTLTexture, camera: ViewportCamera, previous: ViewportCamera, previousFromCurrent: [simd_float4x4],
        reactivity: [Float], into graph: inout PassGraph, currentJitterPixels: SIMD2<Float> = .zero
    ) throws(RenderingError) {
        try motion.requireExtent(of: [depth, objectIDs, reactive])
        try motion.requireFormat(in: [.rg16Float, .rg32Float])
        try reactive.requireFormat(in: [.r8Unorm, .r16Float, .r32Float])
        try RenderingError.require(objectIDs.pixelFormat == .r32Uint, .pixelFormat(objectIDs.pixelFormat))
        try RenderingError.require(
            previousFromCurrent.count == reactivity.count && UInt32(exactly: reactivity.count) != nil && currentJitterPixels.x.isFinite && currentJitterPixels.y.isFinite, .parameters)
        let function = depth.pixelFormat.isDepth ? "frame_inputs_depth" : "frame_inputs"
        let inputs = EffectLibrary.pass(
            function, textures: [motion, reactive, depth, objectIDs],
            buffers: [
                .value(try camera.view(width: motion.width, height: motion.height, jitter: currentJitterPixels)), .value(try previous.view(of: motion).camera),
                .array(previousFromCurrent.isEmpty ? [matrix_identity_float4x4] : previousFromCurrent), .array(reactivity.isEmpty ? [0] : reactivity), .value(UInt32(reactivity.count))
            ], grid: .threads(MTLSize(width: motion.width, height: motion.height, depth: 1)))
        try EffectLibrary.encode([inputs], into: &graph)
    }

    public static func temporalUpscale(
        _ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler, objectIDs: any MTLTexture, camera: ViewportCamera, previous: ViewportCamera, previousFromCurrent: [simd_float4x4],
        reactivity: [Float], into graph: inout PassGraph
    ) throws(RenderingError) {
        let reactive: any MTLTexture =
            switch frame.reactiveMask {
            case let reactive? where !frame.motionIncludesJitter && frame.motionScale == .one: reactive
            default: throw .unmet(.parameters)
            }
        try frame.color.requireExtent(of: [frame.motion, reactive])
        try frameInputs(
            depth: frame.depth, objectIDs: objectIDs, motion: frame.motion, reactive: reactive, camera: camera, previous: previous, previousFromCurrent: previousFromCurrent, reactivity: reactivity,
            into: &graph, currentJitterPixels: frame.jitter)
        let projected = TemporalUpscaler.Frame(
            color: frame.color, depth: frame.depth, motion: frame.motion, into: frame.output, at: frame.time, previousTime: frame.previousTime, jitter: frame.jitter,
            depthReversed: camera.order == .reversed, reactiveMask: reactive, exposure: frame.exposure, preExposure: frame.preExposure, inputRegion: frame.inputRegion)
        try graph.encode(projected, using: upscaler)
    }

    public static func bounceLight(
        lighting: any MTLTexture, position: any MTLTexture, normals: any MTLTexture, motion: any MTLTexture, destination: any MTLTexture, eye: SIMD3<Float>, previousEye: SIMD3<Float>, frame: UInt32,
        radiusPixels: Float, radiusWorld: Float, positionTolerance: Float, session: ComputeEffectSession, into graph: inout PassGraph, historyWeight: Float = 0.86,
        reprojection: (objectIDs: any MTLTexture, previousFromCurrent: [simd_float4x4])? = nil
    ) throws(RenderingError) {
        try destination.requireExtent(of: [lighting, position, normals, motion] + [reprojection?.objectIDs].compactMap(\.self))
        let transforms = reprojection?.previousFromCurrent ?? []
        try RenderingError.require(reprojection.map { $0.objectIDs.pixelFormat == .r32Uint } ?? true, .parameters)
        try RenderingError.require(UInt32(exactly: transforms.count) != nil, .capacity(transforms.count, limit: Int(UInt32.max)))
        try RenderingError.require([radiusPixels, radiusWorld, historyWeight, positionTolerance].allSatisfy(\.isFinite) && radiusPixels > 0 && radiusWorld > 0 && positionTolerance > 0, .parameters)
        let width = destination.width
        let height = destination.height
        let cache = try session.resources(of: BounceHistory.self, for: (width, height, radiusPixels, radiusWorld), in: graph) { allocator throws(RenderingError) in
            let exchange = { (format: MTLPixelFormat, label: String) throws(RenderingError) -> TextureExchange in
                TextureExchange(
                    try allocator.texture(width: width, height: height, pixelFormat: format, label: label), try allocator.texture(width: width, height: height, pixelFormat: format, label: label))
            }
            return BounceHistory(
                mean: try exchange(.rgba16Float, "Bounce.Mean"), state: try exchange(.rgba16Float, "Bounce.State"), distance: try exchange(.r32Float, "Bounce.Distance"),
                sample: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.Sample"),
                seeds: try allocator.seedArguments(MTLSize(width: width, height: height, depth: 1), label: "Bounce.Seeds"))
        }
        let (mean, nextMean) = graph.exchange(cache.mean)
        let (state, nextState) = graph.exchange(cache.state)
        let (distance, nextDistance) = graph.exchange(cache.distance)
        let share = min(max(0, historyWeight), 1)
        let settings = metal_accumulation(
            interval: 1, half_life: share < 1 ? -1 / log2(max(share, .leastNormalMagnitude)) : .infinity, response: 3, clip: 1.25, certainty: 3, separation: 0, turn: .infinity, exposure: 1)
        let resolved: [(any MTLTexture)?] = [destination, nextMean, nextState, nextDistance, cache.sample, motion, position, mean, state, distance, reprojection?.objectIDs]
        let passes = [
            EffectLibrary.seed("field_zero", arguments: cache.seeds, textures: [distance]),
            EffectLibrary.pass("bounce_light", textures: [cache.sample, lighting, position, normals], buffers: [.value(SIMD2(radiusPixels, radiusWorld)), .value(frame)]),
            EffectLibrary.pass(
                "bounce_light_resolve", textures: resolved,
                buffers: [
                    .value(settings), .array(transforms.isEmpty ? [matrix_identity_float4x4] : transforms), .value(UInt32(transforms.count)), .value(positionTolerance), .value(eye),
                    .value(previousEye)
                ])
        ]
        try EffectLibrary.encode(passes, into: &graph, retiring: cache.seeds)
    }
}
