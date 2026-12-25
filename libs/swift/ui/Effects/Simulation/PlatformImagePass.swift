internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
public import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum PlatformImagePass: Sendable {
    private struct BounceHistory: Sendable {
        struct Frame: Sendable {
            let mean: any MTLTexture
            let state: any MTLTexture
            let distance: any MTLTexture
            var eye: SIMD3<Float>
        }

        let frames: AlternatingFrames<Frame>
        let sample: any MTLTexture
        let seeds: any MTLBuffer
    }

    public static func imagePyramid(
        source: any MTLTexture, levels: Int, session: ComputeEffectSession, into graph: inout PassGraph, reduction: PyramidReduction = .average, pixelFormat: MTLPixelFormat = .rgba16Float
    ) throws(RenderingError) -> any MTLTexture {
        let pyramid = try session.pyramid(of: Self.self, width: source.width, height: source.height, pixelFormat: pixelFormat, levels: levels, in: &graph)
        let base = pyramid.levels[0]
        try base.validateField(inputs: [source], device: graph.commandQueue.device)
        try EffectLibrary.encode(ImagePyramid.passes(of: source, into: pyramid.levels, reduction: reduction), into: &graph)
        return pyramid.texture
    }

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
        let function = depth.pixelFormat.isDepth ? "frame_inputs_depth" : "frame_inputs"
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

    public static func bounceLight(
        lighting: any MTLTexture, position: any MTLTexture, normals: any MTLTexture, motion: any MTLTexture, destination: any MTLTexture, eye: SIMD3<Float>, frame: UInt32, radiusPixels: Float, radiusWorld: Float,
        positionTolerance: Float, session: ComputeEffectSession, into graph: inout PassGraph, historyWeight: Float = 0.86,
        reprojection: (objectIDs: any MTLTexture, previousFromCurrent: [simd_float4x4])? = nil
    ) throws(RenderingError) {
        try destination.validateField(inputs: [lighting, position, normals, motion] + [reprojection?.objectIDs].compactMap(\.self), device: graph.commandQueue.device)
        let transforms = reprojection?.previousFromCurrent ?? []
        try RenderingError.require(reprojection.map { $0.objectIDs.pixelFormat == .r32Uint } ?? true, .parameters)
        try RenderingError.require(UInt32(exactly: transforms.count) != nil, .capacity(transforms.count, limit: Int(UInt32.max)))
        try RenderingError.require([radiusPixels, radiusWorld, historyWeight, positionTolerance].allSatisfy(\.isFinite) && radiusPixels > 0 && radiusWorld > 0 && positionTolerance > 0, .parameters)
        let width = destination.width
        let height = destination.height
        let cache = try session.resources(of: BounceHistory.self, for: (width, height, radiusPixels, radiusWorld), in: graph) { allocator throws(RenderingError) in
            let frame: () throws(RenderingError) -> BounceHistory.Frame = { () throws(RenderingError) in
                BounceHistory.Frame(
                    mean: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.Mean"),
                    state: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.State"),
                    distance: try allocator.texture(width: width, height: height, pixelFormat: .r32Float, label: "Bounce.Distance"), eye: eye)
            }
            return BounceHistory(
                frames: AlternatingFrames(held: try frame(), next: try frame()),
                sample: try allocator.texture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.Sample"),
                seeds: try allocator.seedArguments(MTLSize(width: width, height: height, depth: 1), label: "Bounce.Seeds"))
        }
        let (held, next) = cache.frames.advance { $0.eye = eye }
        let passes = [
            EffectLibrary.seed("field_zero", arguments: cache.seeds, textures: [held.distance]),
            EffectLibrary.pass("bounce_light", textures: [cache.sample, lighting, position, normals], buffers: [.value(SIMD2(radiusPixels, radiusWorld)), .value(frame)]),
            EffectLibrary.pass(
                "bounce_light_resolve",
                textures: [destination, next.mean, next.state, next.distance, cache.sample, motion, position, held.mean, held.state, held.distance, reprojection?.objectIDs],
                buffers: [
                    .value(AccumulationParameters(historyWeight: historyWeight, response: 3)), .array(transforms.isEmpty ? [matrix_identity_float4x4] : transforms),
                    .value(UInt32(transforms.count)), .value(positionTolerance), .value(eye), .value(held.eye)
                ])
        ]
        try EffectLibrary.encode(passes, into: &graph, retiring: cache.seeds)
    }

    public static var learnedToneWeightCount: Int { MemoryLayout<LearnedToneModelRecord>.size / MemoryLayout<Float>.stride }

    public static func learnedTone(
        source: any MTLTexture, thumbnail: any MTLTexture, destination: any MTLTexture, weights: [Float], session: ComputeEffectSession, into graph: inout PassGraph,
        grid: SIMD3<UInt32> = SIMD3(16, 16, 8), strength: Float = 1, gainStops: ClosedRange<Float> = -8...8, thumbnailRadius: Float = 0.5, luminance: ClosedRange<Float> = 0...1
    ) throws(RenderingError) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [source], device: device)
        try destination.validateField(inputs: [thumbnail], device: device, matchingSize: false)
        try RenderingError.require(
            weights.count == learnedToneWeightCount && weights.allSatisfy(\.isFinite) && strength.isFinite && gainStops.lowerBound.isFinite && gainStops.upperBound.isFinite && thumbnailRadius.isFinite
                && thumbnailRadius >= 0 && grid.x > 0 && grid.y > 0 && grid.z > 1 && luminance.lowerBound.isFinite && luminance.upperBound.isFinite
                && (luminance.upperBound - luminance.lowerBound).isNormal && luminance.lowerBound < luminance.upperBound, .parameters)
        let (gain, bias) = try session.resources(of: LearnedToneModelRecord.self, for: grid, in: graph) { allocator throws(RenderingError) in
            let lattice: (String) throws(RenderingError) -> any MTLTexture = { label throws(RenderingError) in
                try allocator.texture(width: Int(grid.x), height: Int(grid.y), pixelFormat: .rgba16Float, label: label, depth: Int(grid.z))
            }
            return (try lattice("Tone.Gain"), try lattice("Tone.Bias"))
        }
        let storageLimit = Float(Float16.greatestFiniteMagnitude.exponent)
        let stops = gainStops.clamped(to: -storageLimit...storageLimit)
        let tile = MTLSize(width: min(gain.width, 8), height: min(gain.height, 4), depth: min(gain.depth, 4))
        let extent = MTLSize(width: gain.width, height: gain.height, depth: gain.depth)
        let bytes = tile.width * tile.height * MemoryLayout<SIMD4<Float>>.stride
        let bindings = Pass.bindings([gain, bias, thumbnail], buffers: [.array(weights), .value(thumbnailRadius)]).merging([.threadgroupMemory(0): .threadgroupMemory(bytes)]) { _, length in length }
        let prediction = Pass("learned_tone_predict", bindings: bindings, library: .bundle(EffectLibrary.bundle), grid: .threads(extent, threadsPerThreadgroup: tile))
        let grade = LearnedToneGradeRecord(
            strength: min(max(0, strength), 1), gainStops: .init(x: stops.lowerBound, y: stops.upperBound), luminance: .init(x: luminance.lowerBound, y: luminance.upperBound))
        let apply = EffectLibrary.pass("learned_tone", textures: [destination, source, gain, bias], buffers: [.value(grade)])
        try EffectLibrary.encode([prediction, apply], into: &graph)
    }
}

extension AccumulationParameters {
    internal init(historyWeight: Float, response: Float = 0, clip: Float = 1.25) {
        self.init(interval: 1, halfLife: historyWeight < 1 ? -1 / log2(max(0, historyWeight)) : .infinity, response: response, clip: clip, certainty: 3, separation: 0, turn: .infinity)
    }
}
