internal import Color
internal import CoreGraphics
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct EffectLimitTests {
    @Test func aLimitReadsTheCropAndChannelOfItsPictureAndKeepsItsFloor() async throws {
        let device = try GPU.current.device
        let source = try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>.one }
        let mask = try device.texture(.rgba8, 4, 1) { x, _ in SIMD4(0, [255, 0, 255, 0][x], 255, 255) }
        var picture = FieldPicture.texture(mask)
        picture.region = CGRect(x: 1, y: 0, width: 2, height: 1)
        let effect = Grade([try .fill(.black)]).limited(to: .picture(picture, lane: .y), least: 0.25)
        let output = try await effect.drawn(over: source, as: .rgba32)
        let expected = Raster(width: 2, height: 1, values: [SIMD4<Float>(0.75, 0.75, 0.75, 1), SIMD4(0, 0, 0, 1)])
        try output.expect(matches: expected, within: 0.002)
    }

    @Test func aFractionalMaskPreservesExtendedLinearChannelsAboveWhite() async throws {
        let device = try GPU.current.device
        let source = try device.texture(.rgba32, 3, 1) { _, _ in SIMD4<Float>(4, 2, 1, 1) }
        let mask = try device.texture(.rgba32, 3, 1) { x, _ in SIMD4<Float>(Float(x) / 2, 0, 0, 1) }
        let effect = Grade([.exposure(stops: -1)]).limited(to: .picture(.texture(mask), lane: .x), space: .sceneLinear())
        let output = try await effect.drawn(over: source, as: .rgba32, context: EffectContext(destination: .extendedLinearSRGB))
        let expected = Raster(width: 3, height: 1, values: [SIMD4<Float>(4, 2, 1, 1), SIMD4(3, 1.5, 0.75, 1), SIMD4(2, 1, 0.5, 1)])
        try output.expect(matches: expected, within: 0.002)
    }

    @Test func aMultipliedLayerDarkensByTheShareOfItsMaskInLinearLight() async throws {
        let device = try GPU.current.device
        let source = try device.texture(.rgba32, 3, 1) { _, _ in SIMD4<Float>(0.5, 0.5, 0.5, 1) }
        let mask = try device.texture(.rgba32, 3, 1) { x, _ in SIMD4<Float>(Float(x) / 2, 0, 0, 1) }
        let effect = Grade([.exposure(stops: -1)]).limited(to: .picture(.texture(mask), lane: .x), blend: .multiply, space: .sceneLinear())
        let output = try await effect.drawn(over: source, as: .rgba32, context: EffectContext(destination: .extendedLinearSRGB))
        let expected = Raster(width: 3, height: 1, values: ([0.5, 0.3125, 0.125] as [Float]).map { level in SIMD4(level, level, level, 1) })
        try output.expect(matches: expected, within: 0.002)
    }
}
