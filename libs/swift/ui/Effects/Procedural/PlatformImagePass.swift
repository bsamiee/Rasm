public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public enum PlatformImagePass: Sendable {
    public enum PyramidReduction: UInt32, Sendable { case average, minimum, maximum }

    // --- [PYRAMID]

    public static func imagePyramid(
        source: any MTLTexture, levels: Int, session: ComputeEffectSession, into graph: inout PassGraph, reduction: PyramidReduction = .average, pixelFormat: MTLPixelFormat = .rgba16Float
    ) throws(DomainError<MetalPipelineReason>) -> any MTLTexture {
        let pyramid = try session.pyramid(of: Self.self, width: source.width, height: source.height, pixelFormat: pixelFormat, levels: levels, in: &graph)
        let base = pyramid.levels[0]
        try base.validateField(inputs: [source], device: graph.commandQueue.device)
        let operation = try graph.scratch.allocate(reduction.rawValue).gpuAddress
        let reduce = pyramid.levels.indices.dropFirst().map { index in
            ProceduralDispatch("image_pyramid", output: pyramid.levels[index], inputs: [pyramid.levels[index - 1]], buffers: [.address(operation)])
        }
        let importBase = source.pixelFormat.proceduralDepth ? "image_pyramid_depth" : "field_copy"
        try ProceduralDispatch.encode([ProceduralDispatch(importBase, output: base, inputs: [source])] + reduce, into: &graph)
        return pyramid.texture
    }

    // --- [FRAME_INPUTS]

    public static func frameInputs(
        depth: any MTLTexture, objectIDs: any MTLTexture, motion: any MTLTexture, reactive: any MTLTexture, inverseViewProjection: simd_float4x4, previousViewProjection: simd_float4x4,
        previousFromCurrent: [simd_float4x4], reactivity: [Float], into graph: inout PassGraph, currentJitterPixels: SIMD2<Float> = .zero
    ) throws(DomainError<MetalPipelineReason>) {
        let device = graph.commandQueue.device
        try motion.validateField(inputs: [depth, objectIDs, reactive], device: device, formats: [.rg16Float, .rg32Float])
        try reactive.validateField(inputs: [depth, objectIDs], device: device, formats: [.r8Unorm, .r16Float, .r32Float])
        try requireProcedural(
            previousFromCurrent.count == reactivity.count && UInt32(exactly: reactivity.count) != nil && objectIDs.pixelFormat == .r32Uint && currentJitterPixels.x.isFinite
                && currentJitterPixels.y.isFinite, subject: "Frame inputs")
        let inverse = try graph.scratch.allocate(inverseViewProjection).gpuAddress
        let previous = try graph.scratch.allocate(previousViewProjection).gpuAddress
        let transforms = try graph.scratch.allocate((previousFromCurrent.isEmpty ? [matrix_identity_float4x4] : previousFromCurrent).span).gpuAddress
        let mask = try graph.scratch.allocate((reactivity.isEmpty ? [0] : reactivity).span).gpuAddress
        let count = try graph.scratch.allocate(UInt32(reactivity.count)).gpuAddress
        let jitter = try graph.scratch.allocate(currentJitterPixels).gpuAddress
        let inputs = ProceduralDispatch(
            depth.pixelFormat.proceduralDepth ? "frame_inputs_depth" : "frame_inputs", textures: [motion, reactive, depth, objectIDs],
            buffers: [inverse, previous, transforms, mask, count, jitter].map(BufferBinding.address), reads: [depth, objectIDs], writes: [motion, reactive],
            grid: MTLSize(width: motion.width, height: motion.height, depth: 1))
        try ProceduralDispatch.encode([inputs], into: &graph)
    }

    public static func temporalUpscale(
        _ frame: TemporalUpscaler.Frame, using upscaler: TemporalUpscaler, objectIDs: any MTLTexture, unjitteredInverseViewProjection: simd_float4x4, previousUnjitteredViewProjection: simd_float4x4,
        previousFromCurrent: [simd_float4x4], reactivity: [Float], into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let reactive: any MTLTexture =
            switch frame.reactiveMask {
            case let reactive? where !frame.motionIncludesJitter && frame.motionScale == SIMD2(repeating: 1) && frame.motion.width == frame.color.width && frame.motion.height == frame.color.height:
                reactive
            default: throw .init(subject: "Frame inputs", reason: .invalidPassUsage("Scene reprojection requires a reactive mask and unjittered motion in input pixels"))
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
    ) throws(DomainError<MetalPipelineReason>) {
        try destination.validateField(inputs: [lighting, position, normals, motion], device: graph.commandQueue.device)
        try requireProcedural(
            [radiusPixels, radiusWorld, historyWeight, positionTolerance].allSatisfy(\.isFinite) && radiusPixels > 0 && radiusWorld > 0 && positionTolerance > 0, subject: "Bounce light")
        let width = destination.width
        let height = destination.height
        let cache = try session.resources(of: BounceHistory.self, for: (width, height, radiusPixels, radiusWorld), by: ==, on: graph.commandQueue) { () throws(DomainError<MetalPipelineReason>) in
            BounceHistory(
                previous: try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.History"),
                position: try session.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Bounce.WorldPosition"),
                sample: try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.Sample"),
                resolved: try session.makeTexture(width: width, height: height, pixelFormat: .rgba16Float, label: "Bounce.Resolve"),
                initialized: try session.initializationMarker(label: "Bounce.Initialized"))
        }
        let radius = try graph.scratch.allocate(SIMD2(radiusPixels, radiusWorld)).gpuAddress
        let seed = try graph.scratch.allocate(frame).gpuAddress
        let history = try graph.scratch.allocate(SIMD2(min(max(0, historyWeight), 1), positionTolerance)).gpuAddress
        let passes = [
            ProceduralDispatch("bounce_light", output: cache.sample, inputs: [lighting, position, normals], buffers: [.address(radius), .address(seed)]),
            ProceduralDispatch(
                "bounce_light_resolve", output: cache.resolved, inputs: [cache.sample, motion, position, cache.previous, cache.position], buffers: [.address(history), .buffer(cache.initialized)],
                reads: [cache.initialized]), ProceduralDispatch("field_copy", output: cache.previous, inputs: [cache.resolved]),
            ProceduralDispatch("field_copy", output: cache.position, inputs: [position]), ProceduralDispatch("field_copy", output: destination, inputs: [cache.resolved])
        ]
        try ProceduralDispatch.encode(passes, into: &graph, marking: cache.initialized)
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
    ) throws(DomainError<MetalPipelineReason>) {
        let device = graph.commandQueue.device
        try destination.validateField(inputs: [source], device: device)
        try destination.validateField(inputs: [thumbnail], device: device, matchingSize: false)
        try requireProcedural(
            weights.count == 8 * 7 + 6 * 9 && weights.allSatisfy(\.isFinite) && strength.isFinite && grid.x > 0 && grid.y > 0 && grid.z > 1 && UInt64(grid.y) * UInt64(grid.z) <= UInt64(Int.max),
            subject: "Learned tone")
        let allocator = ComputeEffectSession(device: device)
        let height = Int(grid.y) * Int(grid.z)
        let gain = try allocator.makeTexture(width: Int(grid.x), height: height, pixelFormat: .rgba16Float, label: "Tone.Gain")
        let bias = try allocator.makeTexture(width: Int(grid.x), height: height, pixelFormat: .rgba16Float, label: "Tone.Bias")
        let tile = try graph.scratch.allocate(SIMD2(grid.x, grid.y)).gpuAddress
        let parameters = try graph.scratch.allocate(weights.span).gpuAddress
        let amount = try graph.scratch.allocate(min(max(0, strength), 1)).gpuAddress
        let prediction = ProceduralDispatch(
            "learned_tone_predict", textures: [gain, bias, thumbnail], buffers: [.address(tile), .address(parameters)], reads: [thumbnail], writes: [gain, bias],
            grid: MTLSize(width: gain.width, height: gain.height, depth: 1))
        let apply = ProceduralDispatch("learned_tone", output: destination, inputs: [source, gain, bias], buffers: [.address(tile), .address(amount)])
        try ProceduralDispatch.encode([prediction, apply], into: &graph)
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
