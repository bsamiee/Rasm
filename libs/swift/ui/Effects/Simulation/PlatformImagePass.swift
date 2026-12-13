@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum PlatformImagePass: Sendable {
    public enum PyramidReduction: UInt32, Sendable {
        case average
        case minimum
        case maximum
    }

    // --- [PYRAMID]

    public static func imagePyramid(
        source: any MTLTexture, levels: Int, session: ComputeEffectSession, into graph: inout PassGraph, reduction: PyramidReduction = .average, pixelFormat: MTLPixelFormat = .rgba16Float
    ) throws(RenderingError) -> any MTLTexture {
        let pyramid = try session.pyramid(of: Self.self, width: source.width, height: source.height, pixelFormat: pixelFormat, levels: levels, in: &graph)
        let base = pyramid.levels[0]
        try base.validateField(inputs: [source], device: graph.commandQueue.device)
        let reduce = pyramid.levels.indices.dropFirst().map { index in
            EffectLibrary.pass("image_pyramid", textures: [pyramid.levels[index], pyramid.levels[index - 1]], buffers: [.value(reduction.rawValue)])
        }
        let importBase = source.pixelFormat.proceduralDepth ? "image_pyramid_depth" : "field_copy"
        try EffectLibrary.encode([EffectLibrary.pass(importBase, textures: [base, source])] + reduce, into: &graph)
        return pyramid.texture
    }

    // --- [FRAME_INPUTS]

    public static func frameInputs(
        depth: any MTLTexture, objectIDs: any MTLTexture, motion: any MTLTexture, reactive: any MTLTexture, inverseViewProjection: simd_float4x4, previousViewProjection: simd_float4x4,
        previousFromCurrent: [simd_float4x4], reactivity: [Float], into graph: inout PassGraph, currentJitterPixels: SIMD2<Float> = .zero
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try motion.validateField(inputs: [depth, objectIDs, reactive], device: device, formats: [.rg16Float, .rg32Float])
        try reactive.validateField(inputs: [depth, objectIDs], device: device, formats: [.r8Unorm, .r16Float, .r32Float])
        try RenderingError.require(objectIDs.pixelFormat == .r32Uint, .pixelFormat(objectIDs.pixelFormat))
        try RenderingError.require(
            previousFromCurrent.count == reactivity.count && UInt32(exactly: reactivity.count) != nil && currentJitterPixels.x.isFinite && currentJitterPixels.y.isFinite, .parameters)
        let function = depth.pixelFormat.proceduralDepth ? "frame_inputs_depth" : "frame_inputs"
        let inputs = EffectLibrary.pass(
            function, textures: [motion, reactive, depth, objectIDs],
            buffers: [
                .value(inverseViewProjection), .value(previousViewProjection), .array(previousFromCurrent.isEmpty ? [matrix_identity_float4x4] : previousFromCurrent),
                .array(reactivity.isEmpty ? [0] : reactivity), .value(UInt32(reactivity.count)), .value(currentJitterPixels)
            ], grid: .threads(MTLSize(width: motion.width, height: motion.height, depth: 1)))
        try EffectLibrary.encode([inputs], into: &graph)
    }

    public static func temporalUpscale(
        _ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler, objectIDs: any MTLTexture, unjitteredInverseViewProjection: simd_float4x4, previousUnjitteredViewProjection: simd_float4x4,
        previousFromCurrent: [simd_float4x4], reactivity: [Float], into graph: inout PassGraph
    ) throws(RenderingError) {
        let reactive: any MTLTexture =
            switch frame.reactiveMask {
            case let reactive? where !frame.motionIncludesJitter && frame.motionScale == SIMD2(repeating: 1) && frame.motion.width == frame.color.width && frame.motion.height == frame.color.height:
                reactive
            default: throw .init(.unmet(.parameters))
            }
        try frame.color.validateField(inputs: [frame.motion, reactive], device: graph.commandQueue.device)
        try frameInputs(
            depth: frame.depth, objectIDs: objectIDs, motion: frame.motion, reactive: reactive, inverseViewProjection: unjitteredInverseViewProjection,
            previousViewProjection: previousUnjitteredViewProjection, previousFromCurrent: previousFromCurrent, reactivity: reactivity, into: &graph, currentJitterPixels: frame.jitter)
        try graph.encode(frame, using: upscaler)
    }

    // --- [BOUNCE_LIGHT]

    public static func bounceLight(
        lighting: any MTLTexture, position: any MTLTexture, normals: any MTLTexture, motion: any MTLTexture, destination: any MTLTexture, frame: UInt32, radiusPixels: Float, radiusWorld: Float,
        positionTolerance: Float, session: ComputeEffectSession, into graph: inout PassGraph, historyWeight: Float = 0.86
    ) throws(RenderingError) {
        try destination.validateField(inputs: [lighting, position, normals, motion], device: graph.commandQueue.device)
        try RenderingError.require(
            [radiusPixels, radiusWorld, historyWeight, positionTolerance].allSatisfy(\.isFinite) && radiusPixels > 0 && radiusWorld > 0 && positionTolerance > 0, .parameters)
        let width = destination.width
        let height = destination.height
        let cache = try session.resources(of: BounceHistory.self, for: (width, height, radiusPixels, radiusWorld), in: graph) { () throws(RenderingError) in
            BounceHistory(
                previous: try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.History"),
                position: try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Bounce.WorldPosition"),
                sample: try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.Sample"),
                resolved: try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.Resolve"),
                initialized: try session.initializationMarker(label: "Bounce.Initialized"))
        }
        let passes = [
            EffectLibrary.pass("bounce_light", textures: [cache.sample, lighting, position, normals], buffers: [.value(SIMD2(radiusPixels, radiusWorld)), .value(frame)]),
            EffectLibrary.pass(
                "bounce_light_resolve", textures: [cache.resolved, cache.sample, motion, position, cache.previous, cache.position],
                buffers: [.value(SIMD2(min(max(0, historyWeight), 1), positionTolerance)), .buffer(cache.initialized)]),
            EffectLibrary.pass("field_copy", textures: [cache.position, position]), EffectLibrary.pass("field_copy", textures: [destination, cache.resolved])
        ]
        try EffectLibrary.encode(passes, into: &graph, marking: cache.initialized, preserving: [(cache.resolved, cache.previous)])
    }

    private struct BounceHistory: Sendable {
        let previous: any MTLTexture
        let position: any MTLTexture
        let sample: any MTLTexture
        let resolved: any MTLTexture
        let initialized: any MTLBuffer
    }

    // --- [TONE]

    public static func learnedTone(
        source: any MTLTexture, thumbnail: any MTLTexture, destination: any MTLTexture, weights: [Float], into graph: inout PassGraph, grid: SIMD3<UInt32> = SIMD3(16, 16, 8), strength: Float = 1
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [source], device: device)
        try destination.validateField(inputs: [thumbnail], device: device, matchingSize: false)
        try RenderingError.require(
            weights.count == 8 * 7 + 6 * 9 && weights.allSatisfy(\.isFinite) && strength.isFinite && grid.x > 0 && grid.y > 0 && grid.z > 1 && UInt64(grid.y) * UInt64(grid.z) <= UInt64(Int.max), .parameters)
        let allocator = ComputeEffectSession(device: device)
        let height = Int(grid.y) * Int(grid.z)
        let gain = try allocator.makeTexture(width: Int(grid.x), height: height, pixelFormat: .rgba16Float, label: "Tone.Gain")
        let bias = try allocator.makeTexture(width: Int(grid.x), height: height, pixelFormat: .rgba16Float, label: "Tone.Bias")
        let tile = SIMD2(grid.x, grid.y)
        let prediction = EffectLibrary.pass(
            "learned_tone_predict", textures: [gain, bias, thumbnail], buffers: [.value(tile), .array(weights)], grid: .threads(MTLSize(width: gain.width, height: gain.height, depth: 1)))
        let apply = EffectLibrary.pass("learned_tone", textures: [destination, source, gain, bias], buffers: [.value(tile), .value(min(max(0, strength), 1))])
        try EffectLibrary.encode([prediction, apply], into: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension MTLPixelFormat {
    fileprivate var proceduralDepth: Bool {
        switch self {
        case .depth16Unorm, .depth24Unorm_stencil8, .depth32Float, .depth32Float_stencil8: true
        default: false
        }
    }
}
