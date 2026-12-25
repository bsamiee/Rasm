internal import EffectsLayout
@unsafe @preconcurrency public import Metal
public import Rendering
internal import simd

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum WeatherLayer: Sendable {
    public enum Kind: Equatable, Sendable {
        case rain
        case snow
    }

    public struct PrecipitationAppearance: Equatable, Sendable {
        public var trailLengthInCells: Float
        public var tailWidth: Float
        public var tailOpacity: Float
        public var headOpacity: Float
        public var opacityFalloff: Float
        public var edgeSoftness: Float

        public init(trailLengthInCells: Float = 1, tailWidth: Float = 0.42, tailOpacity: Float = 0.18, headOpacity: Float = 0.92, opacityFalloff: Float = 1.25, edgeSoftness: Float = 0.65) {
            self.trailLengthInCells = trailLengthInCells
            self.tailWidth = tailWidth
            self.tailOpacity = tailOpacity
            self.headOpacity = headOpacity
            self.opacityFalloff = opacityFalloff
            self.edgeSoftness = edgeSoftness
        }
    }

    public struct SnowAppearance: Equatable, Sendable {
        public var lightDirection: SIMD3<Float>
        public var directLight: SIMD3<Float>
        public var diffuseLight: SIMD3<Float>
        public var skyFill: Float
        public var relief: Float
        public var sparkle: Float
        public var sparkleDensity: Float
        public var sparkleScale: Float
        public var edgeOcclusion: Float

        public init(
            lightDirection: SIMD3<Float> = SIMD3(0.45, 0.78, 0.42), directLight: SIMD3<Float> = SIMD3(1.04, 1.01, 0.96), diffuseLight: SIMD3<Float> = SIMD3(0.74, 0.83, 0.96), skyFill: Float = 0.35,
            relief: Float = 0.18, sparkle: Float = 0.55, sparkleDensity: Float = 0.015, sparkleScale: Float = 24, edgeOcclusion: Float = 0.18
        ) {
            self.lightDirection = lightDirection
            self.directLight = directLight
            self.diffuseLight = diffuseLight
            self.skyFill = skyFill
            self.relief = relief
            self.sparkle = sparkle
            self.sparkleDensity = sparkleDensity
            self.sparkleScale = sparkleScale
            self.edgeOcclusion = edgeOcclusion
        }
    }

    public static func precipitation(
        _ kind: Kind, source: any MTLTexture, worldPosition: any MTLTexture, rayDirections: any MTLTexture, destination: any MTLTexture, camera: SIMD3<Float>, distance: ClosedRange<Float>,
        time: Float, into graph: inout PassGraph, flakeSpacing: Float = 0.3, amount: Varying = 0.35, wind: SIMD3<Float> = .zero, shutter: Float = 1.0 / 60, haze: Float = 0,
        tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0, millimetersPerHour: Float? = nil, fallSpeed: Float? = nil, radius: Varying? = nil, gusts: Float = 0.2, sway: Float? = nil,
        backlightEV: Float = 1, layers: Int = 6, gustFrequency: Float? = nil, appearance: PrecipitationAppearance = PrecipitationAppearance()
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, worldPosition, rayDirections], device: graph.commandQueue.device)
        let rain = kind == .rain
        let rate = millimetersPerHour ?? (rain ? 8 : 2)
        let speed = fallSpeed ?? (rain ? 9 : 1)
        let sway = sway ?? (rain ? 0 : 0.035)
        let scalar = [camera.x, camera.y, camera.z, wind.x, wind.y, wind.z, distance.lowerBound, distance.upperBound, time, shutter, flakeSpacing, haze, rate, speed, gusts, sway]
        let unit = [appearance.tailWidth, appearance.tailOpacity, appearance.headOpacity, appearance.edgeSoftness]
        let light = exp2(backlightEV)
        let validDistance = distance.lowerBound >= 0 && distance.upperBound > distance.lowerBound
        let validMotion = [shutter, rate, speed, gusts, sway].allSatisfy { $0 >= 0 } && (gustFrequency.map { $0.isFinite && $0 >= 0 } ?? true)
        let validAppearance = unit.allSatisfy((Float.zero...1).contains) && [appearance.trailLengthInCells, appearance.opacityFalloff].allSatisfy(\.isFinite)
        let validScatter = flakeSpacing > 0 && amount.value.isFinite && (radius?.value.isFinite ?? true) && (1...WeatherRecord.maximumLayers).contains(layers)
        let validTrail = appearance.trailLengthInCells >= 0 && appearance.opacityFalloff > 0
        let valid = [validDistance, validMotion, validAppearance, validScatter, validTrail, scalar.allSatisfy(\.isFinite), light.isFinite].allSatisfy(\.self)
        try RenderingError.require(valid, .parameters)
        let planes = Int((Double(layers) * Double(distance.upperBound) / (Double(distance.upperBound) - Double(distance.lowerBound))).rounded(.up)) + 1
        try RenderingError.require(planes <= WeatherRecord.maximumPlanes, .capacity(planes, limit: WeatherRecord.maximumPlanes))
        let slope = Double(4.1) * pow(Double(max(rate, .leastNormalMagnitude)), -0.21)
        let reference = Double(4.1) * pow(8.0, -0.21)
        let concentration = rate == 0 ? 0 : rain ? exp((reference - slope) * 0.7) * reference / slope : sqrt(Double(rate) / 2)
        let size = radius ?? Varying(rain ? (0.7 + log(2.0) / slope) / 2000 : 0.004)
        let scatter = Scatter(
            spacing: Double(flakeSpacing), size: size, density: Varying(concentration * amount.value, follows: amount.follows, least: amount.least), levels: 3, growth: rain ? 0.65 : 0.85, seed: seed)
        try RenderingError.require(scatter.pictures.isEmpty, .parameters)
        let tintColor = SIMD4<Float>(tint.x * light, tint.y * light, tint.z * light, min(max(0, tint.w), 1))
        let velocity = wind - SIMD3<Float>(0, speed, 0)
        let boundedHaze = max(0, haze)
        let record = WeatherRecord(
            scatter: scatter.record(at: Double(time)), tint: tintColor, camera: camera, wind: velocity, view: SIMD2(distance.lowerBound, distance.upperBound), shutter: shutter, gusts: gusts,
            sway: sway, haze: boundedHaze, layers: UInt32(layers), gustRate: gustFrequency ?? -1, trailCells: appearance.trailLengthInCells, tailWidth: appearance.tailWidth,
            tailOpacity: appearance.tailOpacity, headOpacity: appearance.headOpacity, trailFalloff: appearance.opacityFalloff, edgeSoftness: appearance.edgeSoftness)
        let frame = try graph.scratch.allocate(WeatherFrameRecord())
        let schedule = try graph.scratch.allocate([WeatherPlaneRecord](repeating: WeatherPlaneRecord(), count: planes).span)
        let buffers: [Pass.Argument] = [.value(record), .buffer(frame.buffer, offset: frame.offset), .buffer(schedule.buffer, offset: schedule.offset)]
        let plan = EffectLibrary.pass("weather_plan", textures: [rayDirections], buffers: buffers, grid: .threads(MTLSize(width: planes, height: 1, depth: 1)))
        let effect = EffectLibrary.pass("weather_layer", textures: [destination, source, worldPosition, rayDirections], buffers: buffers)
        try EffectLibrary.encode([plan, effect], into: &graph)
    }

    public static func cover(
        source: any MTLTexture, worldPosition: any MTLTexture, normals: any MTLTexture, skyExposure: any MTLTexture, destination: any MTLTexture, amount: Float, height: Float, feather: Float,
        grain: Float, into graph: inout PassGraph, tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0, edgeNoise: Float = 0.2, depthShade: Float = 0.25,
        slopeDegrees: ClosedRange<Float> = 32...55, appearance: SnowAppearance = SnowAppearance()
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, worldPosition, normals, skyExposure], device: graph.commandQueue.device)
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
        let record = SnowCoverRecord(
            tint: tint, sun: appearance.directLight, sky: appearance.diffuseLight, light: direction / directionSquared.squareRoot(), slope: slope, amount: min(max(0, amount), 1), grain: grain,
            height: height, feather: feather, erosion: edgeNoise, shade: depthShade, seed: seed, sparkle: appearance.sparkle, sparkleDensity: appearance.sparkleDensity,
            occlusion: appearance.edgeOcclusion, relief: appearance.relief, skyFill: appearance.skyFill, sparkleScale: appearance.sparkleScale)
        let effect = EffectLibrary.pass("snow_cover", textures: [destination, source, worldPosition, normals, skyExposure], buffers: [.value(record)])
        try EffectLibrary.encode([effect], into: &graph)
    }
}
