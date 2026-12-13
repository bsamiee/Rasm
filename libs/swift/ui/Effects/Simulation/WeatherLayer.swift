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
        time: Float, flakeSpacing: Float, amount: Float, into graph: inout PassGraph, wind: SIMD3<Float> = .zero, shutter: Float = 1.0 / 60, haze: Float = 0, tint: SIMD4<Float> = SIMD4(repeating: 1),
        seed: UInt32 = 0
    ) throws(RenderingError) {
        try destination.validateField(inputs: [source, worldPosition, rayDirections], device: graph.commandQueue.device)
        let valid =
            [camera.x, camera.y, camera.z, wind.x, wind.y, wind.z, distance.lowerBound, distance.upperBound, time, shutter, flakeSpacing, amount, haze].allSatisfy(\.isFinite)
            && distance.lowerBound >= 0 && distance.upperBound > distance.lowerBound && flakeSpacing > 0 && shutter >= 0
        try RenderingError.require(valid, .parameters)
        let values: [Pass.Argument] = [
            .value(SIMD4(camera.x, camera.y, camera.z, max(0, haze))), .value(SIMD4(wind.x, wind.y, wind.z, shutter)),
            .value(SIMD4(time, min(max(0, amount), 1), kind == .snow ? 1 : 0, flakeSpacing)), .value(tint), .value(SIMD2(distance.lowerBound, distance.upperBound)), .value(seed)
        ]
        let effect = EffectLibrary.pass("weather_layer", textures: [destination, source, worldPosition, rayDirections], buffers: values)
        try EffectLibrary.encode([effect], into: &graph)
    }

    // --- [COVER]

    public static func cover(
        source: any MTLTexture, worldPosition: any MTLTexture, normals: any MTLTexture, skyExposure: any MTLTexture, destination: any MTLTexture, amount: Float, height: Float, feather: Float,
        grain: Float, into graph: inout PassGraph, tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0
    ) throws(RenderingError) {
        try destination.validateField(inputs: [source, worldPosition, normals, skyExposure], device: graph.commandQueue.device)
        try RenderingError.require([amount, height, feather, grain].allSatisfy(\.isFinite) && feather > 0 && grain > 0, .parameters)
        let effect = EffectLibrary.pass(
            "snow_cover", textures: [destination, source, worldPosition, normals, skyExposure],
            buffers: [.value(SIMD4(min(max(0, amount), 1), grain, height, feather)), .value(tint), .value(seed)])
        try EffectLibrary.encode([effect], into: &graph)
    }
}
