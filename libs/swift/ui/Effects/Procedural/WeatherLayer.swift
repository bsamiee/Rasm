public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

public enum WeatherLayer: Sendable {
    public enum Kind: Equatable, Sendable { case rain, snow }

    // --- [PRECIPITATION]

    public static func precipitation(
        _ kind: Kind, source: any MTLTexture, worldPosition: any MTLTexture, rayDirections: any MTLTexture, destination: any MTLTexture, camera: SIMD3<Float>, distance: ClosedRange<Float>,
        time: Float, flakeSpacing: Float, amount: Float, into graph: inout PassGraph, wind: SIMD3<Float> = .zero, shutter: Float = 1.0 / 60, haze: Float = 0, tint: SIMD4<Float> = SIMD4(repeating: 1),
        seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) {
        try destination.validateField(inputs: [source, worldPosition, rayDirections], device: graph.commandQueue.device)
        let valid =
            [camera.x, camera.y, camera.z, wind.x, wind.y, wind.z, distance.lowerBound, distance.upperBound, time, shutter, flakeSpacing, amount, haze].allSatisfy(\.isFinite)
            && distance.lowerBound >= 0 && distance.upperBound > distance.lowerBound && flakeSpacing > 0 && shutter >= 0
        try requireProcedural(valid, subject: "Precipitation")
        let values = [SIMD4(camera.x, camera.y, camera.z, max(0, haze)), SIMD4(wind.x, wind.y, wind.z, shutter), SIMD4(time, min(max(0, amount), 1), kind == .snow ? 1 : 0, flakeSpacing), tint]
        let uniforms = try values.map { value throws(DomainError<MetalPipelineReason>) in BufferBinding.address(try graph.scratch.allocate(value).gpuAddress) }
        let range = try graph.scratch.allocate(SIMD2(distance.lowerBound, distance.upperBound)).gpuAddress
        let randomness = try graph.scratch.allocate(seed).gpuAddress
        let effect = ProceduralDispatch("weather_layer", output: destination, inputs: [source, worldPosition, rayDirections], buffers: uniforms + [.address(range), .address(randomness)])
        try ProceduralDispatch.encode([effect], into: &graph)
    }

    // --- [COVER]

    public static func cover(
        source: any MTLTexture, worldPosition: any MTLTexture, normals: any MTLTexture, skyExposure: any MTLTexture, destination: any MTLTexture, amount: Float, height: Float, feather: Float,
        grain: Float, into graph: inout PassGraph, tint: SIMD4<Float> = SIMD4(repeating: 1), seed: UInt32 = 0
    ) throws(DomainError<MetalPipelineReason>) {
        try destination.validateField(inputs: [source, worldPosition, normals, skyExposure], device: graph.commandQueue.device)
        try requireProcedural([amount, height, feather, grain].allSatisfy(\.isFinite) && feather > 0 && grain > 0, subject: "Surface cover")
        let coverage = try graph.scratch.allocate(SIMD4(min(max(0, amount), 1), grain, height, feather)).gpuAddress
        let ink = try graph.scratch.allocate(tint).gpuAddress
        let randomness = try graph.scratch.allocate(seed).gpuAddress
        let effect = ProceduralDispatch("snow_cover", output: destination, inputs: [source, worldPosition, normals, skyExposure], buffers: [.address(coverage), .address(ink), .address(randomness)])
        try ProceduralDispatch.encode([effect], into: &graph)
    }
}
