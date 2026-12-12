public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct FinishingDepth: Sendable {
    public enum Direction: Sendable {
        case forward
        case reversed
    }

    public let texture: any MTLTexture
    public let direction: Direction
    public let clearValue: Float
    public let discontinuity: Float

    public init(texture: any MTLTexture, direction: Direction, clearValue: Float, discontinuity: Float) {
        self.texture = texture
        self.direction = direction
        self.clearValue = clearValue.isFinite ? simd_clamp(clearValue, 0, 1) : direction == .forward ? 1 : 0
        self.discontinuity = discontinuity.isFinite ? max(Float.ulpOfOne, discontinuity) : 0.01
    }

    var sign: Float { direction == .forward ? 1 : -1 }

    var isNative: Bool { [.depth16Unorm, .depth32Float, .depth32Float_stencil8].contains(texture.pixelFormat) }

    var isSupported: Bool { isNative || [.r16Float, .r16Unorm, .r32Float].contains(texture.pixelFormat) }
}

public struct FinishingLight: Sendable {
    public enum Emitter: Sendable {
        case directional(toward: SIMD3<Float>)
        case point(position: SIMD3<Float>, range: Float)
    }

    public let emitter: Emitter
    public let radiance: SIMD3<Float>
    public let angularRadius: Float
    public let shadowDistance: Float
    public let rim: Float

    public init(emitter: Emitter, radiance: SIMD3<Float>, angularRadius: Float = 0, shadowDistance: Float = 0, rim: Float = 0) {
        self.emitter = emitter
        self.radiance = radiance
        self.angularRadius = angularRadius
        self.shadowDistance = shadowDistance
        self.rim = rim
    }

    fileprivate func uniforms() throws(DomainError<MetalPipelineReason>) -> [SIMD4<Float>] {
        let (location, positioned) =
            switch emitter {
            case .directional(let toward): (SIMD4(toward, 0), simd_length_squared(toward) > 0)
            case .point(let position, let range): (SIMD4(position, range), range > 0)
            }
        try FinishingPass.require(
            (0..<4).allSatisfy { location[$0].isFinite } && (0..<3).allSatisfy { radiance[$0].isFinite && radiance[$0] >= 0 } && positioned
                && [angularRadius, shadowDistance, rim].allSatisfy(\.isFinite), "Depth relight")
        return [location, SIMD4(radiance, simd_clamp(angularRadius, 0, 1)), SIMD4(max(0, shadowDistance), simd_clamp(rim, 0, 1), 0, 0)]
    }
}

public struct FinishingHatchLayer: Sendable {
    public let angle: Angle
    public let spacing: Float
    public let length: Float
    public let pressure: Float
    public let onset: Float
    public let softness: Float
    public let jitter: Float

    public init(angle: Angle, spacing: Float, length: Float, pressure: Float, onset: Float, softness: Float, jitter: Float) {
        self.angle = angle
        self.spacing = spacing
        self.length = length
        self.pressure = pressure
        self.onset = onset
        self.softness = softness
        self.jitter = jitter
    }

    var isValid: Bool { angle.radians.isFinite && [spacing, length, pressure, softness].allSatisfy { value in value.isFinite && value > 0 } && onset.isFinite && jitter.isFinite }
}

public struct FinishingInkPlate: Sendable {
    public enum Screen: UInt32, Sendable {
        case round
        case ellipse
        case diamond
        case square
        case line
        case wavyLine
        case cross
    }

    public let color: SIMD3<Float>
    public let screen: Screen
    public let angle: Angle
    public let spacing: Float
    public let offset: SIMD2<Float>

    public init(color: SIMD3<Float>, screen: Screen, angle: Angle, spacing: Float, offset: SIMD2<Float> = .zero) {
        self.color = color
        self.screen = screen
        self.angle = angle
        self.spacing = spacing
        self.offset = offset
    }

    var isValid: Bool { (0..<3).allSatisfy { color[$0].isFinite && color[$0] >= 0 } && angle.radians.isFinite && spacing.isFinite && spacing > 0 && offset.x.isFinite && offset.y.isFinite }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum FinishingPass: Sendable {
    public enum HazeSource: Sendable {
        case darkChannel(radius: UInt8)
        case depth(any MTLTexture, density: Float)
    }

    // --- [FINISHING]

    public static func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, map: FinishingGainMap, to gain: any MTLTexture, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        try encode("finishing_encode_gain", to: gain, from: [standard, hdr], uniforms: gainUniforms(map, weight: 0), into: &graph)
    }

    public static func gainMap(
        standard: any MTLTexture, gain: any MTLTexture, map: FinishingGainMap, displayHeadroom: Float, to output: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(output: output, source: [gain], in: graph, matchingSize: false)
        let weights = gainUniforms(map, weight: map.weight(at: displayHeadroom))
        try encode("finishing_apply_gain", to: output, from: [standard, gain], uniforms: weights, into: &graph, aligned: [standard])
    }

    public static func lightLeak(
        _ settings: FinishingLightLeak, source: any MTLTexture, to output: any MTLTexture, context: EffectContext, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try encode(
            "finishing_leak_image", to: output, from: [source],
            uniforms: [settings.animation(at: context.time), premultiplied(settings.color, context), SIMD4(Float(bitPattern: settings.seed), 0, 0, 0)], into: &graph)
    }

    public static func deband(_ settings: FinishingDeband, source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph) throws(DomainError<MetalPipelineReason>) {
        let radius = min(settings.radius, Float(max(output.width, output.height)))
        try encode("finishing_deband_image", to: output, from: [source], uniforms: [SIMD4(radius, settings.threshold, settings.dither, 0)], into: &graph)
    }

    public static func edgeAntialias(
        _ settings: FinishingAntialiasing, source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, protection: (any MTLTexture)? = nil
    ) throws(DomainError<MetalPipelineReason>) {
        try encode(
            "finishing_edge_antialias_image", to: output, from: [source, protection ?? source],
            uniforms: [SIMD4(settings.threshold, Float(settings.searchLength), protection == nil ? 0 : 1, settings.encoding == .linear ? 1 : 0)], into: &graph)
    }

    public static func lineEngraving(
        _ settings: FinishingEngraving, source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, relief: FinishingRelief<any MTLTexture>? = nil, context: EffectContext = .idle
    ) throws(DomainError<MetalPipelineReason>) {
        let input = relief?.binding
        try encode(
            "finishing_engrave_image", to: output, from: [source, input?.map ?? source],
            uniforms: [settings.settings, premultiplied(settings.ink, context), premultiplied(settings.paper, context), SIMD4(input?.encoding ?? 0, 0, 0, 0)], into: &graph)
    }

    private static func gainUniforms(_ map: FinishingGainMap, weight: Float) -> [SIMD4<Float>] { map.coefficients.map { SIMD4($0, 0) } + [SIMD4(weight, map.channels == .luminance ? 1 : 0, 0, 0)] }

    // --- [DEPTH]

    public static func depthRelight(
        source: any MTLTexture, depth: FinishingDepth, camera: ViewportCamera, lights: [FinishingLight], roughness: Float, priorIllumination: Float, shadowBias: Float, to output: any MTLTexture,
        into graph: inout PassGraph, normals: (any MTLTexture)? = nil, albedo: (any MTLTexture)? = nil
    ) throws(DomainError<MetalPipelineReason>) {
        try require([roughness, priorIllumination, shadowBias].allSatisfy(\.isFinite) && priorIllumination > 0 && shadowBias >= 0 && lights.count <= 128 && depth.isSupported, "Depth relight")
        let metadata = [
            SIMD4(depth.discontinuity, depth.clearValue, depth.sign, shadowBias), SIMD4(simd_clamp(roughness, 0, 1), normals == nil ? 0 : 1, albedo == nil ? 0 : 1, Float(lights.count)),
            SIMD4(priorIllumination, 0, 0, 0)
        ]
        let lighting = try lights.map { light throws(DomainError<MetalPipelineReason>) in try light.uniforms() }
        try encode(
            depth.isNative ? "finishing_depth_relight_native" : "finishing_depth_relight", to: output, from: [source, depth.texture, normals ?? source, albedo ?? source],
            uniforms: camera.uniforms + metadata + Array(lighting.joined()), into: &graph)
    }

    public static func cameraMotionBlur(
        source: any MTLTexture, depth: FinishingDepth, current: ViewportCamera, previous: ViewportCamera, shutterAngle: Angle, maximumRadius: Float, taps: UInt8, to output: any MTLTexture,
        into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(output: output, source: [source, depth.texture], in: graph)
        try require(shutterAngle.radians.isFinite && maximumRadius.isFinite && maximumRadius >= 0 && taps > 0 && depth.isSupported, "Camera motion blur")
        let allocator = ComputeEffectSession(device: output.device)
        let velocity = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .rgba32Float, label: "Finishing.CameraVelocity")
        let maxima = try allocator.makeTexture(width: (output.width + 7) / 8, height: (output.height + 7) / 8, pixelFormat: .rgba32Float, label: "Finishing.CameraVelocityMaxima")
        let (a, b, c, d) = previous.clipFromWorld.columns
        let shutter = Float(simd_clamp(shutterAngle.degrees / 360, 0, 1))
        let matrix = current.uniforms + [SIMD4(shutter, min(maximumRadius, Float(max(output.width, output.height))) * 2, depth.clearValue, 0), a, b, c, d]
        let parameters = try graph.scratch.allocate(matrix.span)
        let gather = try graph.scratch.allocate(SIMD4(Float(taps), depth.discontinuity, depth.sign, 0))
        try ProceduralDispatch.encode(
            [
                ProceduralDispatch(
                    depth.isNative ? "finishing_camera_velocity_native" : "finishing_camera_velocity", output: velocity, inputs: [depth.texture], buffers: [.address(parameters.gpuAddress)]),
                ProceduralDispatch("finishing_camera_motion_max", output: maxima, inputs: [velocity]),
                ProceduralDispatch("finishing_camera_motion_blur", output: output, inputs: [source, velocity, maxima], buffers: [.address(gather.gpuAddress)])
            ], into: &graph)
    }

    // --- [IMAGE_FILTERS]

    public static func guidedFilter(
        source: any MTLTexture, guide: any MTLTexture, radius: UInt16, edgeTolerance: Float, to output: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(output: output, source: [source, guide], in: graph)
        try require(edgeTolerance.isFinite && edgeTolerance > 0 && edgeTolerance * edgeTolerance > 0 && (edgeTolerance * edgeTolerance).isFinite, "Guided filter")
        let stages = try guidedStages(source, guide: guide, radius: radius, tolerance: edgeTolerance, channels: 4, output: output, into: &graph)
        try ProceduralDispatch.encode(stages, into: &graph)
    }

    public static func detailPyramid(
        source: any MTLTexture, gains: [Float], edgeThreshold: Float, shadows: Float, highlights: Float, to output: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(output: output, source: [source], in: graph)
        try require(!gains.isEmpty && gains.allSatisfy { value in value.isFinite && value >= 0 } && [edgeThreshold, shadows, highlights].allSatisfy(\.isFinite) && edgeThreshold > 0, "Detail pyramid")
        let maximum = max(0, Int.bitWidth - max(source.width, source.height).leadingZeroBitCount - 1)
        let count = min(gains.count, maximum)
        let pyramid = try PlatformImagePass.imagePyramid(source: source, levels: count + 1, session: ComputeEffectSession(device: source.device), into: &graph, pixelFormat: .rgba32Float)
        let padded = Array(gains.prefix(count)) + Array(repeating: Float(1), count: (4 - count % 4) % 4)
        let details = stride(from: 0, to: padded.count, by: 4).map { index in SIMD4(padded[index], padded[index + 1], padded[index + 2], padded[index + 3]) }
        let controls = SIMD4(edgeThreshold, simd_clamp(shadows, 0, 1), simd_clamp(highlights, 0, 1), Float(count))
        try encode("finishing_detail_pyramid", to: output, from: [source, pyramid], uniforms: [controls] + details, into: &graph)
    }

    public static func dehaze(
        source: any MTLTexture, haze: HazeSource, air: SIMD3<Float>, strength: Float, minimumTransmission: Float, refinementRadius: UInt16, edgeTolerance: Float, to output: any MTLTexture,
        into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) {
        let inputs =
            switch haze {
            case .darkChannel: [source]
            case .depth(let depth, _): [source, depth]
            }
        try validate(output: output, source: inputs, in: graph)
        try require(
            (0..<3).allSatisfy { air[$0].isFinite && air[$0] > 0 } && [strength, minimumTransmission, edgeTolerance].allSatisfy(\.isFinite) && minimumTransmission > 0 && minimumTransmission <= 1
                && edgeTolerance > 0 && edgeTolerance * edgeTolerance > 0 && (edgeTolerance * edgeTolerance).isFinite, "Dehaze")
        let allocator = ComputeEffectSession(device: output.device)
        let alpha = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .r32Float, label: "Finishing.Haze")
        let refined = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .r32Float, label: "Finishing.HazeRefined")
        let atmosphere = try graph.scratch.allocate(SIMD4(air, 0)).gpuAddress
        let estimate: [ProceduralDispatch] =
            switch haze {
            case .depth(let depth, let density):
                try { () throws(DomainError<MetalPipelineReason>) -> [ProceduralDispatch] in
                    try require(density.isFinite && density >= 0, "Depth haze")
                    let amount = try graph.scratch.allocate(density).gpuAddress
                    return [ProceduralDispatch("finishing_depth_haze", output: alpha, inputs: [depth], buffers: [.address(amount)])]
                }()
            case .darkChannel(let radius):
                try { () throws(DomainError<MetalPipelineReason>) -> [ProceduralDispatch] in
                    let horizontal = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .r32Float, label: "Finishing.DarkHorizontal")
                    let range = Float(radius)
                    let x = try graph.scratch.allocate(SIMD4(range, 0, 0, 0)).gpuAddress
                    let y = try graph.scratch.allocate(SIMD4(range, 1, 0, 0)).gpuAddress
                    return [
                        ProceduralDispatch("finishing_dark_channel", output: horizontal, inputs: [source], buffers: [.address(atmosphere), .address(x)]),
                        ProceduralDispatch("finishing_dark_channel", output: alpha, inputs: [horizontal], buffers: [.address(atmosphere), .address(y)])
                    ]
                }()
            }
        let filtering = try guidedStages(alpha, guide: source, radius: refinementRadius, tolerance: edgeTolerance, channels: 1, output: refined, into: &graph)
        let response = try graph.scratch.allocate(SIMD4(simd_clamp(strength, 0, 1), minimumTransmission, 0, 0)).gpuAddress
        let recovery = ProceduralDispatch("finishing_dehaze", output: output, inputs: [source, refined], buffers: [.address(atmosphere), .address(response)])
        try ProceduralDispatch.encode(estimate + filtering + [recovery], into: &graph)
    }

    // --- [FILTER_STAGES]

    private static func guidedStages(
        _ source: any MTLTexture, guide: any MTLTexture, radius: UInt16, tolerance: Float, channels: UInt32, output: any MTLTexture, into graph: inout PassGraph
    ) throws(DomainError<MetalPipelineReason>) -> [ProceduralDispatch] {
        switch radius {
        case 0: return [ProceduralDispatch("field_copy", output: output, inputs: [source])]
        default:
            let width = (source.width + 3) / 4
            let height = ((source.height + 3) / 4) * Int(channels)
            let allocator = ComputeEffectSession(device: source.device)
            let first = try allocator.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.GuideA")
            let second = try allocator.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.GuideB")
            let channelCount = try graph.scratch.allocate(channels).gpuAddress
            let span = Float((min(max(source.width, source.height), Int(radius)) + 3) / 4)
            let options = [SIMD4(span, 0, Float(channels), 0), SIMD4(span, 1, Float(channels), tolerance * tolerance), SIMD4(span, 1, Float(channels), 0)]
            let parameters = try options.map { value throws(DomainError<MetalPipelineReason>) in try graph.scratch.allocate(value).gpuAddress }
            let fits = [parameters[0], parameters[1], parameters[0], parameters[2]].enumerated().map { index, settings in
                ProceduralDispatch("finishing_guided_box", output: index.isMultiple(of: 2) ? second : first, inputs: [index.isMultiple(of: 2) ? first : second], buffers: [.address(settings)])
            }
            return [ProceduralDispatch("finishing_guided_moments", output: first, inputs: [source, guide], buffers: [.address(channelCount)])] + fits + [
                ProceduralDispatch("finishing_guided_filter", output: output, inputs: [guide, first], buffers: [.address(channelCount)])
            ]
        }
    }

    // --- [DISPATCH]

    static func encode(
        _ function: String, to output: any MTLTexture, from inputs: [any MTLTexture], uniforms: [SIMD4<Float>], into graph: inout PassGraph, aligned: [any MTLTexture]? = nil
    ) throws(DomainError<MetalPipelineReason>) {
        try validate(output: output, source: aligned ?? inputs, in: graph)
        let parameters = try graph.scratch.allocate(uniforms.span).gpuAddress
        try ProceduralDispatch.encode([ProceduralDispatch(function, output: output, inputs: inputs, buffers: [.address(parameters)])], into: &graph)
    }

    static func validate(output: any MTLTexture, source: [any MTLTexture], in graph: borrowing PassGraph, matchingSize: Bool = true) throws(DomainError<MetalPipelineReason>) {
        try output.validateField(inputs: source, device: graph.commandQueue.device, matchingSize: matchingSize)
        try require(output.usage.contains(.shaderWrite) && source.allSatisfy { image in image.usage == .unknown || image.usage.contains(.shaderRead) }, output.label ?? "Finishing image")
    }

    static func require(_ valid: Bool, _ subject: String) throws(DomainError<MetalPipelineReason>) {
        switch valid {
        case true: ()
        case false: throw .init(subject: subject, reason: .invalidPassUsage("Incompatible finishing resources or parameters"))
        }
    }

    static func premultiplied(_ color: Color, _ context: EffectContext) -> SIMD4<Float> {
        let straight = context.resolveRGBA(color)
        return SIMD4(straight.x * straight.w, straight.y * straight.w, straight.z * straight.w, straight.w)
    }
}
