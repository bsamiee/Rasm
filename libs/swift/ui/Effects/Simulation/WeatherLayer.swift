internal import EffectsLayout
internal import Foundation
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum WeatherLayer: Sendable {
    public enum Kind: Equatable, Sendable {
        case rain
        case snow
    }

    // --- [PRECIPITATION]

    public static func precipitation(
        _ kind: Kind, source: any MTLTexture, worldPosition: any MTLTexture, rayDirections: any MTLTexture, destination: any MTLTexture, camera: SIMD3<Float>, distance: ClosedRange<Float>,
        time: Float, flakeSpacing: Float = 0.3, amount: Varying = 0.35, into graph: inout PassGraph, wind: SIMD3<Float> = .zero, shutter: Float = 1.0 / 60, haze: Float = 0,
        tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0, millimetersPerHour: Float? = nil, fallSpeed: Float? = nil, radius: Varying? = nil, gusts: Float = 0.2,
        sway: Float? = nil, backlightEV: Float = 1, layers: Int = 6
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, worldPosition, rayDirections], device: graph.commandQueue.device)
        let rain = kind == .rain
        let rate = millimetersPerHour ?? (rain ? 8 : 2)
        let speed = fallSpeed ?? (rain ? 9 : 1)
        let sway = sway ?? (rain ? 0 : 0.035)
        let scalar = [camera.x, camera.y, camera.z, wind.x, wind.y, wind.z, distance.lowerBound, distance.upperBound, time, shutter, flakeSpacing, haze, rate, speed, gusts, sway, backlightEV]
        let valid =
            scalar.allSatisfy(\.isFinite) && amount.value.isFinite && (radius?.value.isFinite ?? true) && distance.lowerBound >= 0 && distance.upperBound > distance.lowerBound
            && flakeSpacing > 0 && shutter >= 0 && rate >= 0 && speed >= 0 && gusts >= 0 && sway >= 0 && 1...8 ~= layers
        try RenderingError.require(valid, .parameters)
        let slope = Double(4.1) * pow(Double(max(rate, .leastNormalMagnitude)), -0.21)
        let reference = Double(4.1) * pow(8.0, -0.21)
        let concentration = rate == 0 ? 0 : rain ? exp((reference - slope) * 0.7) * reference / slope : sqrt(Double(rate) / 2)
        let size = radius ?? Varying(rain ? (0.7 + log(2.0) / slope) / 2000 : 0.004)
        let scatter = Scatter(
            spacing: Double(flakeSpacing), size: size, density: Varying(concentration * amount.value, follows: amount.follows, least: amount.least), levels: 3,
            growth: rain ? 0.65 : 0.85, seed: seed)
        try RenderingError.require(scatter.picture == nil, .parameters)
        let light = exp2(backlightEV)
        let record = WeatherRecord(
            scatter: scatter.record(at: Double(time)), tint: SIMD4(tint.x * light, tint.y * light, tint.z * light, min(max(0, tint.w), 1)), camera: camera, wind: wind - SIMD3(0, speed, 0),
            view: SIMD2(distance.lowerBound, distance.upperBound), shutter: shutter, gusts: gusts, sway: sway, haze: max(0, haze), layers: UInt32(layers))
        let effect = EffectLibrary.pass("weather_layer", textures: [destination, source, worldPosition, rayDirections], buffers: [.value(record)])
        try EffectLibrary.encode([effect], into: &graph)
    }

    // --- [COVER]

    public static func cover(
        source: any MTLTexture, worldPosition: any MTLTexture, normals: any MTLTexture, skyExposure: any MTLTexture, destination: any MTLTexture, amount: Float, height: Float, feather: Float,
        grain: Float, into graph: inout PassGraph, tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0, edgeNoise: Float = 0.2,
        depthShade: Float = 0.25, slopeDegrees: ClosedRange<Float> = 32...55
    ) throws(RenderingError) {
        try destination.validateWrite(inputs: [source, worldPosition, normals, skyExposure], device: graph.commandQueue.device)
        try RenderingError.require(
            [amount, height, feather, grain, edgeNoise, depthShade].allSatisfy(\.isFinite) && feather > 0 && grain > 0 && 0...1 ~= edgeNoise && 0...1 ~= depthShade
                && slopeDegrees.lowerBound >= 0 && slopeDegrees.lowerBound < slopeDegrees.upperBound && slopeDegrees.upperBound < 90, .parameters)
        let slope = SIMD2(cos(slopeDegrees.upperBound * .pi / 180), cos(slopeDegrees.lowerBound * .pi / 180))
        let record = SnowCoverRecord(
            tint: tint, slope: slope, amount: min(max(0, amount), 1), grain: grain, height: height, feather: feather, erosion: edgeNoise, shade: depthShade, seed: seed)
        let effect = EffectLibrary.pass(
            "snow_cover", textures: [destination, source, worldPosition, normals, skyExposure], buffers: [.value(record)])
        try EffectLibrary.encode([effect], into: &graph)
    }
}
