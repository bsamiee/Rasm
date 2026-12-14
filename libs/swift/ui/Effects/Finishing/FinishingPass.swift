@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI
internal import simd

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

    fileprivate func uniforms() throws(RenderingError) -> [SIMD4<Float>] {
        let (location, positioned) =
            switch emitter {
            case .directional(let toward): (SIMD4(toward, 0), simd_length_squared(toward) > 0)
            case .point(let position, let range): (SIMD4(position, range), range > 0)
            }
        try RenderingError.require(
            (0..<4).allSatisfy { location[$0].isFinite } && (0..<3).allSatisfy { radiance[$0].isFinite && radiance[$0] >= 0 } && positioned
                && [angularRadius, shadowDistance, rim].allSatisfy(\.isFinite), .parameters)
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
    public struct Configuration: Equatable, Sendable {
        public var maximumLights: Int
        public var velocityTileSize: Int
        public var guidedDownsampleFactor: Int
        public var maximumHatchLayers: Int
        public var contourSharpnessScale: Float
        public var structureTensorBaseSigma: Float
        public var structureTensorCoherenceScale: Float

        public static let standard = Self()

        public init(
            maximumLights: Int = 128, velocityTileSize: Int = 8, guidedDownsampleFactor: Int = 4, maximumHatchLayers: Int = 64, contourSharpnessScale: Float = 0.035,
            structureTensorBaseSigma: Float = 0.65, structureTensorCoherenceScale: Float = 1.85
        ) {
            self.maximumLights = max(1, maximumLights)
            self.velocityTileSize = max(1, velocityTileSize)
            self.guidedDownsampleFactor = max(1, guidedDownsampleFactor)
            self.maximumHatchLayers = max(1, maximumHatchLayers)
            self.contourSharpnessScale = max(Float.ulpOfOne, contourSharpnessScale)
            self.structureTensorBaseSigma = max(Float.ulpOfOne, structureTensorBaseSigma)
            self.structureTensorCoherenceScale = max(0, structureTensorCoherenceScale)
        }
    }

    public enum HazeSource: Sendable {
        case darkChannel(radius: UInt8)
        case depth(any MTLTexture, density: Float)
    }

    // --- [FINISHING]

    public static func encodeGain(standard: any MTLTexture, hdr: any MTLTexture, map: FinishingGainMap, to gain: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try validate(output: gain, source: [standard, hdr], in: graph)
        try EffectLibrary.encode([EffectLibrary.pass("finishing_encode_gain", textures: [gain, standard, hdr], buffers: [.array(gainUniforms(map, weight: 0))])], into: &graph)
    }

    public static func gainMap(
        standard: any MTLTexture, gain: any MTLTexture, map: FinishingGainMap, displayHeadroom: Float, to output: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        try validate(output: output, source: [gain], in: graph, matchingSize: false)
        try validate(output: output, source: [standard], in: graph)
        let weights = gainUniforms(map, weight: map.weight(at: displayHeadroom))
        try EffectLibrary.encode([EffectLibrary.pass("finishing_apply_gain", textures: [output, standard, gain], buffers: [.array(weights)])], into: &graph)
    }

    public static func lightLeak(_ settings: FinishingLightLeak, source: any MTLTexture, to output: any MTLTexture, context: EffectContext, into graph: inout PassGraph) throws(RenderingError) {
        try validate(output: output, source: [source], in: graph)
        let uniforms = [settings.animation(at: context.time), premultiplied(settings.color, context), SIMD4(Float(bitPattern: settings.seed), 0, 0, 0)]
        try EffectLibrary.encode([EffectLibrary.pass("finishing_leak_image", textures: [output, source], buffers: [.array(uniforms)])], into: &graph)
    }

    public static func deband(_ settings: FinishingDeband, source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph) throws(RenderingError) {
        try validate(output: output, source: [source], in: graph)
        let radius = min(settings.radius, Float(max(output.width, output.height)))
        try EffectLibrary.encode([EffectLibrary.pass("finishing_deband_image", textures: [output, source], buffers: [.value(SIMD4(radius, settings.threshold, settings.dither, 0))])], into: &graph)
    }

    public static func edgeAntialias(
        _ settings: FinishingAntialiasing, source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, protection: (any MTLTexture)? = nil
    ) throws(RenderingError) {
        let inputs = [source, protection ?? source]
        try validate(output: output, source: inputs, in: graph)
        let controls = SIMD4(settings.threshold, Float(settings.searchLength), protection == nil ? 0 : 1, settings.encoding == .linear ? 1 : 0)
        try EffectLibrary.encode([EffectLibrary.pass("finishing_edge_antialias_image", textures: [output] + inputs, buffers: [.value(controls)])], into: &graph)
    }

    public static func lineEngraving(
        _ settings: FinishingEngraving, source: any MTLTexture, to output: any MTLTexture, into graph: inout PassGraph, relief: FinishingRelief<any MTLTexture>? = nil, context: EffectContext = .idle
    ) throws(RenderingError) {
        let input = relief?.binding
        let inputs = [source, input?.map ?? source]
        try validate(output: output, source: inputs, in: graph)
        let uniforms = [settings.settings, premultiplied(settings.ink, context), premultiplied(settings.paper, context), SIMD4(input?.encoding ?? 0, 0, 0, 0)]
        try EffectLibrary.encode([EffectLibrary.pass("finishing_engrave_image", textures: [output] + inputs, buffers: [.array(uniforms)])], into: &graph)
    }

    private static func gainUniforms(_ map: FinishingGainMap, weight: Float) -> [SIMD4<Float>] { map.coefficients.map { SIMD4($0, 0) } + [SIMD4(weight, map.channels == .luminance ? 1 : 0, 0, 0)] }

    // --- [DEPTH]

    public static func depthRelight(
        source: any MTLTexture, depth: FinishingDepth, camera: ViewportCamera, lights: [FinishingLight], roughness: Float, priorIllumination: Float, shadowBias: Float, to output: any MTLTexture,
        into graph: inout PassGraph, normals: (any MTLTexture)? = nil, albedo: (any MTLTexture)? = nil, configuration: Configuration = .standard
    ) throws(RenderingError) {
        let inputs = [source, depth.texture, normals ?? source, albedo ?? source]
        try validate(output: output, source: inputs, in: graph)
        try RenderingError.require(
            [roughness, priorIllumination, shadowBias].allSatisfy(\.isFinite) && priorIllumination > 0 && shadowBias >= 0 && lights.count <= configuration.maximumLights && depth.isSupported,
            .parameters)
        let metadata = [
            SIMD4(depth.discontinuity, depth.clearValue, depth.sign, shadowBias), SIMD4(simd_clamp(roughness, 0, 1), normals == nil ? 0 : 1, albedo == nil ? 0 : 1, Float(lights.count)),
            SIMD4(priorIllumination, 0, 0, 0)
        ]
        let lighting = try lights.map { light throws(RenderingError) in try light.uniforms() }
        let uniforms = camera.uniforms + metadata + Array(lighting.joined())
        let pass = EffectLibrary.pass(depth.isNative ? "finishing_depth_relight_native" : "finishing_depth_relight", textures: [output] + inputs, buffers: [.array(uniforms)])
        try EffectLibrary.encode([pass], into: &graph)
    }

    public static func cameraMotionBlur(
        source: any MTLTexture, depth: FinishingDepth, current: ViewportCamera, previous: ViewportCamera, shutterAngle: Angle, maximumRadius: Float, taps: UInt8, to output: any MTLTexture,
        into graph: inout PassGraph, configuration: Configuration = .standard
    ) throws(RenderingError) {
        try validate(output: output, source: [source, depth.texture], in: graph)
        try RenderingError.require(shutterAngle.radians.isFinite && maximumRadius.isFinite && maximumRadius >= 0 && taps > 0 && depth.isSupported, .parameters)
        let tile = configuration.velocityTileSize
        let allocator = ComputeEffectSession(device: output.device)
        let velocity = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .rgba32Float, label: "Finishing.CameraVelocity")
        let maxima = try allocator.makeTexture(width: (output.width + tile - 1) / tile, height: (output.height + tile - 1) / tile, pixelFormat: .rgba32Float, label: "Finishing.CameraVelocityMaxima")
        let (a, b, c, d) = previous.clipFromWorld.columns
        let shutter = Float(simd_clamp(shutterAngle.degrees / 360, 0, 1))
        let matrix = current.uniforms + [SIMD4(shutter, min(maximumRadius, Float(max(output.width, output.height))) * 2, depth.clearValue, 0), a, b, c, d]
        let gather = SIMD4(Float(taps), depth.discontinuity, depth.sign, Float(tile))
        try EffectLibrary.encode(
            [
                EffectLibrary.pass(depth.isNative ? "finishing_camera_velocity_native" : "finishing_camera_velocity", textures: [velocity, depth.texture], buffers: [.array(matrix)]),
                EffectLibrary.pass("finishing_camera_motion_max", textures: [maxima, velocity], buffers: [.value(UInt32(tile))]),
                EffectLibrary.pass("finishing_camera_motion_blur", textures: [output, source, velocity, maxima], buffers: [.value(gather)])
            ], into: &graph)
    }

    // --- [IMAGE_FILTERS]

    public static func guidedFilter(
        source: any MTLTexture, guide: any MTLTexture, radius: UInt16, edgeTolerance: Float, to output: any MTLTexture, into graph: inout PassGraph, configuration: Configuration = .standard
    ) throws(RenderingError) {
        try validate(output: output, source: [source, guide], in: graph)
        try RenderingError.require(edgeTolerance.isFinite && edgeTolerance > 0 && edgeTolerance * edgeTolerance > 0 && (edgeTolerance * edgeTolerance).isFinite, .parameters)
        let stages = try guidedStages(source, guide: guide, radius: radius, tolerance: edgeTolerance, channels: 4, output: output, configuration: configuration)
        try EffectLibrary.encode(stages, into: &graph)
    }

    public static func detailPyramid(
        source: any MTLTexture, gains: [Float], edgeThreshold: Float, shadows: Float, highlights: Float, to output: any MTLTexture, into graph: inout PassGraph
    ) throws(RenderingError) {
        try validate(output: output, source: [source], in: graph)
        try RenderingError.require(
            !gains.isEmpty && gains.allSatisfy { value in value.isFinite && value >= 0 } && [edgeThreshold, shadows, highlights].allSatisfy(\.isFinite) && edgeThreshold > 0, .parameters)
        let maximum = max(0, Int.bitWidth - max(source.width, source.height).leadingZeroBitCount - 1)
        let count = min(gains.count, maximum)
        let pyramid = try PlatformImagePass.imagePyramid(source: source, levels: count + 1, session: ComputeEffectSession(device: source.device), into: &graph, pixelFormat: .rgba32Float)
        let padded = Array(gains.prefix(count)) + Array(repeating: Float(1), count: (4 - count % 4) % 4)
        let details = stride(from: 0, to: padded.count, by: 4).map { index in SIMD4(padded[index], padded[index + 1], padded[index + 2], padded[index + 3]) }
        let controls = SIMD4(edgeThreshold, simd_clamp(shadows, 0, 1), simd_clamp(highlights, 0, 1), Float(count))
        try EffectLibrary.encode([EffectLibrary.pass("finishing_detail_pyramid", textures: [output, source, pyramid], buffers: [.array([controls] + details)])], into: &graph)
    }

    public static func dehaze(
        source: any MTLTexture, haze: HazeSource, air: SIMD3<Float>, strength: Float, minimumTransmission: Float, refinementRadius: UInt16, edgeTolerance: Float, to output: any MTLTexture,
        into graph: inout PassGraph, configuration: Configuration = .standard
    ) throws(RenderingError) {
        let inputs =
            switch haze {
            case .darkChannel: [source]
            case .depth(let depth, _): [source, depth]
            }
        try validate(output: output, source: inputs, in: graph)
        try RenderingError.require(
            (0..<3).allSatisfy { air[$0].isFinite && air[$0] > 0 } && [strength, minimumTransmission, edgeTolerance].allSatisfy(\.isFinite) && minimumTransmission > 0 && minimumTransmission <= 1
                && edgeTolerance > 0 && edgeTolerance * edgeTolerance > 0 && (edgeTolerance * edgeTolerance).isFinite, .parameters)
        let allocator = ComputeEffectSession(device: output.device)
        let alpha = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .r32Float, label: "Finishing.Haze")
        let refined = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .r32Float, label: "Finishing.HazeRefined")
        let atmosphere = Pass.Argument.value(SIMD4(air, 0))
        let estimate: [Pass] =
            switch haze {
            case .depth(let depth, let density):
                try { () throws(RenderingError) -> [Pass] in
                    try RenderingError.require(density.isFinite && density >= 0, .parameters)
                    return [EffectLibrary.pass("finishing_depth_haze", textures: [alpha, depth], buffers: [.value(density)])]
                }()
            case .darkChannel(let radius):
                try { () throws(RenderingError) -> [Pass] in
                    let windows = sequence(first: (reach: Int32(0), stride: min(Int32(radius), 1))) { window in
                        let reach = window.reach + window.stride
                        return reach < Int32(radius) ? (reach, min(2 * reach + 1, Int32(radius) - reach)) : nil
                    }
                    let strides = windows.map(\.stride)
                    let reduced = try allocator.makeTexture(width: output.width, height: output.height, pixelFormat: .r32Float, label: "Finishing.DarkReduced")
                    return strides.enumerated().map { index, stride in
                        let (target, previous) = (strides.count - index).isMultiple(of: 2) ? (reduced, alpha) : (alpha, reduced)
                        return EffectLibrary.pass("finishing_dark_channel", textures: [target, index == 0 ? source : previous], buffers: [atmosphere, .value(SIMD2<Int32>(stride, index == 0 ? 0 : 1))])
                    }
                }()
            }
        let filtering = try guidedStages(alpha, guide: source, radius: refinementRadius, tolerance: edgeTolerance, channels: 1, output: refined, configuration: configuration)
        let response = Pass.Argument.value(SIMD4(simd_clamp(strength, 0, 1), minimumTransmission, 0, 0))
        let recovery = EffectLibrary.pass("finishing_dehaze", textures: [output, source, refined], buffers: [atmosphere, response])
        try EffectLibrary.encode(estimate + filtering + [recovery], into: &graph)
    }

    // --- [FILTER_STAGES]

    private static func guidedStages(
        _ source: any MTLTexture, guide: any MTLTexture, radius: UInt16, tolerance: Float, channels: UInt32, output: any MTLTexture, configuration: Configuration
    ) throws(RenderingError) -> [Pass] {
        switch radius {
        case 0: return [EffectLibrary.pass("field_copy", textures: [output, source])]
        default:
            let factor = configuration.guidedDownsampleFactor
            let width = (source.width + factor - 1) / factor
            let height = ((source.height + factor - 1) / factor) * Int(channels)
            let allocator = ComputeEffectSession(device: source.device)
            let first = try allocator.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.GuideA")
            let second = try allocator.makeTexture(width: width, height: height, pixelFormat: .rgba32Float, label: "Finishing.GuideB")
            let channelCount = Pass.Argument.value(channels)
            let span = Float((min(max(source.width, source.height), Int(radius)) + factor - 1) / factor)
            let options = [Pass.Argument.value(SIMD4(span, 0, Float(channels), 0)), .value(SIMD4(span, 1, Float(channels), tolerance * tolerance)), .value(SIMD4(span, 1, Float(channels), 0))]
            let fits = [options[0], options[1], options[0], options[2]].enumerated().map { index, settings in
                EffectLibrary.pass("finishing_guided_box", textures: [index.isMultiple(of: 2) ? second : first, index.isMultiple(of: 2) ? first : second], buffers: [settings])
            }
            let moments = EffectLibrary.pass(
                "finishing_guided_moments", textures: [first, source, guide], buffers: [channelCount], grid: .threads(MTLSize(width: width, height: height / Int(channels), depth: 1)))
            return [moments] + fits + [EffectLibrary.pass("finishing_guided_filter", textures: [output, guide, first], buffers: [channelCount])]
        }
    }

    // --- [VALIDATION]

    static func validate(output: any MTLTexture, source: [any MTLTexture], in graph: borrowing PassGraph, matchingSize: Bool = true) throws(RenderingError) {
        try output.validateField(inputs: source, device: graph.commandQueue.device, matchingSize: matchingSize)
        try RenderingError.require(output.usage.contains(.shaderWrite), .textureUsage(output.usage))
        switch source.first(where: { image in image.usage != .unknown && !image.usage.contains(.shaderRead) }) {
        case let invalid?: throw .init(.unmet(.textureUsage(invalid.usage)))
        case nil: ()
        }
    }

    static func premultiplied(_ color: Color, _ context: EffectContext) -> SIMD4<Float> {
        let straight = context.resolveRGBA(color)
        return SIMD4(straight.x * straight.w, straight.y * straight.w, straight.z * straight.w, straight.w)
    }
}
