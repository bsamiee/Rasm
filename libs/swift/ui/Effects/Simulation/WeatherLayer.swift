internal import CoreGraphics
internal import EffectsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum WeatherLayer: Sendable {
    public enum Kind: Equatable, Sendable {
        case rain
        case snow
    }

    @MemberwiseInit(.public) public struct PrecipitationAppearance: Equatable, Sendable {
        public var trailLengthInCells: Float = 1
        public var tailWidth: Float = 0.42
        public var tailOpacity: Float = 0.18
        public var headOpacity: Float = 0.92
        public var opacityFalloff: Float = 1.25
        public var edgeSoftness: Float = 0.65
    }

    @MemberwiseInit(.public) public struct SnowAppearance: Equatable, Sendable {
        public var lightDirection: SIMD3<Float> = SIMD3(0.45, 0.78, 0.42)
        public var directLight: SIMD3<Float> = SIMD3(1.04, 1.01, 0.96)
        public var diffuseLight: SIMD3<Float> = SIMD3(0.74, 0.83, 0.96)
        public var skyFill: Float = 0.35
        public var relief: Float = 0.18
        public var sparkle: Float = 0.55
        public var sparkleDensity: Float = 0.015
        public var sparkleScale: Float = 24
        public var edgeOcclusion: Float = 0.18
    }

    public static func precipitation(
        _ kind: Kind, source: any MTLTexture, worldPosition: any MTLTexture, rayDirections: any MTLTexture, destination: any MTLTexture, camera: SIMD3<Float>, distance: ClosedRange<Float>,
        time: Double, into graph: inout PassGraph, flakeSpacing: Float = 0.3, amount: Varying = 0.35, wind: SIMD3<Float> = .zero, shutter: Float = 1.0 / 60, haze: Float = 0,
        tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0, millimetersPerHour: Float? = nil, fallSpeed: Float? = nil, radius: Varying? = nil, gusts: Float = 0.2, sway: Float? = nil,
        backlightEV: Float = 1, layers: Int = 6, gustFrequency: Float? = nil, appearance: PrecipitationAppearance = PrecipitationAppearance()
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source, worldPosition, rayDirections])
        let rain = kind == .rain
        let rate = millimetersPerHour ?? (rain ? 8 : 2)
        let speed = fallSpeed ?? (rain ? 9 : 1)
        let sway = sway ?? (rain ? 0 : 0.035)
        let scalar = [camera.x, camera.y, camera.z, wind.x, wind.y, wind.z, distance.lowerBound, distance.upperBound, shutter, flakeSpacing, haze, rate, speed, gusts, sway]
        let unit = [appearance.tailWidth, appearance.tailOpacity, appearance.headOpacity, appearance.edgeSoftness]
        let light = exp2(backlightEV)
        let validDistance = distance.lowerBound >= 0 && distance.upperBound > distance.lowerBound
        let validMotion = [shutter, rate, speed, gusts, sway].allSatisfy { $0 >= 0 } && (gustFrequency.map { $0.isFinite && $0 >= 0 } ?? true)
        let validAppearance = unit.allSatisfy((Float.zero...1).contains) && [appearance.trailLengthInCells, appearance.opacityFalloff].allSatisfy(\.isFinite)
        let validScatter = flakeSpacing > 0 && amount.value.isFinite && (radius?.value.isFinite ?? true) && (1...shader_weather.maximumLayers).contains(layers)
        let validTrail = appearance.trailLengthInCells >= 0 && appearance.opacityFalloff > 0
        let valid = [validDistance, validMotion, validAppearance, validScatter, validTrail, scalar.allSatisfy(\.isFinite), light.isFinite, time.isFinite].allSatisfy(\.self)
        try RenderingError.require(valid, .parameters)
        let slope = Double(4.1) * pow(Double(max(rate, .leastNormalMagnitude)), -0.21)
        let reference = Double(4.1) * pow(8.0, -0.21)
        let concentration = rate == 0 ? 0 : rain ? exp((reference - slope) * 0.7) * reference / slope : sqrt(Double(rate) / 2)
        let size = radius ?? Varying(rain ? (0.7 + log(2.0) / slope) / 2000 : 0.004)
        let scatter = Scatter(
            spacing: Double(flakeSpacing), size: size, density: Varying(concentration * amount.value, follows: amount.follows, least: amount.least), levels: 3, growth: rain ? 0.65 : 0.85, seed: seed)
        try RenderingError.require(scatter.pictures(in: CGSize(width: destination.width, height: destination.height)).isEmpty, .parameters)
        let tintColor = SIMD4<Float>(tint.x * light, tint.y * light, tint.z * light, min(max(0, tint.w), 1))
        let velocity = wind - SIMD3<Float>(0, speed, 0)
        let boundedHaze = max(0, haze)
        let drops = scatter.record(at: time.truncatingRemainder(dividingBy: 1024))
        let record = shader_weather(
            density: drops.density, size: drops.size, elements: drops.elements, tint: tintColor, camera: camera, wind: velocity, nearest: distance.lowerBound, farthest: distance.upperBound,
            shutter: shutter, gusts: gusts, sway: sway, haze: boundedHaze, layers: UInt32(layers), gust_rate: gustFrequency ?? -1, trail_cells: appearance.trailLengthInCells,
            tail_width: appearance.tailWidth, tail_opacity: appearance.tailOpacity, head_opacity: appearance.headOpacity, trail_falloff: appearance.opacityFalloff,
            edge_softness: appearance.edgeSoftness)
        let planes = Int((Double(layers) * Double(distance.upperBound) / (Double(distance.upperBound) - Double(distance.lowerBound))).rounded(.up)) + 1
        try RenderingError.require(planes <= shader_weather.maximumPlanes, .capacity(planes, limit: shader_weather.maximumPlanes))
        let frame = try graph.scratch.allocate(shader_weather_frame())
        let schedule = try graph.scratch.allocate([shader_weather_plane](repeating: shader_weather_plane(), count: planes).span)
        let buffers: [Pass.Argument] = [.value(record), .buffer(frame.buffer, offset: frame.offset), .buffer(schedule.buffer, offset: schedule.offset)]
        let plan = EffectLibrary.pass("weather_plan", textures: [rayDirections], buffers: buffers, grid: .threads(MTLSize(width: planes, height: 1, depth: 1)))
        try EffectLibrary.encode([plan, EffectLibrary.pass("weather_layer", textures: [destination, source, worldPosition, rayDirections], buffers: buffers)], into: &graph)
    }

    public static func cover(
        source: any MTLTexture, worldPosition: any MTLTexture, normals: any MTLTexture, skyExposure: any MTLTexture, destination: any MTLTexture, amount: Float, height: Float, feather: Float,
        grain: Float, into graph: inout PassGraph, tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0, edgeNoise: Float = 0.2, depthShade: Float = 0.25,
        slopeDegrees: ClosedRange<Float> = 32...55, appearance: SnowAppearance = SnowAppearance()
    ) throws(RenderingError) {
        try destination.requireExtent(of: [source, worldPosition, normals, skyExposure])
        let colors = [appearance.directLight, appearance.diffuseLight]
        let unit = [appearance.skyFill, appearance.sparkleDensity, appearance.edgeOcclusion, edgeNoise, depthShade]
        let magnitudes = [appearance.relief, appearance.sparkle, appearance.sparkleScale]
        let direction = appearance.lightDirection
        let directionSquared = simd_length_squared(direction)
        let validTerrain = [amount, height, feather, grain].allSatisfy(\.isFinite) && feather > 0 && grain > 0
        let validAppearance = unit.allSatisfy((Float.zero...1).contains) && magnitudes.allSatisfy { $0.isFinite && $0 >= 0 }
        let validLight = directionSquared.isFinite && directionSquared > 0 && colors.allSatisfy { [$0.x, $0.y, $0.z].allSatisfy { $0.isFinite && $0 >= 0 } }
        let validSlope = slopeDegrees.lowerBound >= 0 && slopeDegrees.lowerBound < slopeDegrees.upperBound && slopeDegrees.upperBound < 90
        try RenderingError.require(validTerrain && validAppearance && validLight && validSlope, .parameters)
        let slope = SIMD2(cos(slopeDegrees.upperBound * .pi / 180), cos(slopeDegrees.lowerBound * .pi / 180))
        let record = shader_snow_cover(
            tint: tint, sun: appearance.directLight, sky: appearance.diffuseLight, light: direction / directionSquared.squareRoot(), slope: slope, amount: min(max(0, amount), 1), grain: grain,
            height: height, feather: feather, erosion: edgeNoise, shade: depthShade, seed: seed, sparkle: appearance.sparkle, sparkle_density: appearance.sparkleDensity,
            occlusion: appearance.edgeOcclusion, relief: appearance.relief, sky_fill: appearance.skyFill, sparkle_scale: appearance.sparkleScale)
        let effect = EffectLibrary.pass("snow_cover", textures: [destination, source, worldPosition, normals, skyExposure], buffers: [.value(record)])
        try EffectLibrary.encode([effect], into: &graph)
    }
}
