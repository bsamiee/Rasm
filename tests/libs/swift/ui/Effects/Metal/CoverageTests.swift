internal import CoreGraphics
internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct CoverageTests {
    @Test func aLimitReadsTheCropAndChannelOfItsPictureAndKeepsItsFloor() async throws {
        let device = try GPU.current.device
        let source = try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>.one }
        let mask = try device.texture(.rgba8, 4, 1) { x, _ in SIMD4(0, [255, 0, 255, 0][x], 255, 255) }
        let output = try device.output(.rgba32, 2, 1)
        let effect = ColorGradeEffect.Blend(color: .black, opacity: 1).limited(least: 0.25)
        let coverage = Coverage.Raster(mask, pixelExtent: CGRect(x: 1, y: 0, width: 2, height: 1), channel: .green)
        _ = try await FrameRing(device: device, depth: .double).submit { graph throws(RenderingError) in
            try effect.encode(EffectTextures(source: source, mask: coverage, destination: output, session: ComputeEffectSession(device: device)), in: EffectFrame(covering: output), into: &graph)
        }.completion()
        let expected = Raster(width: 2, height: 1, values: [SIMD4<Float>(0.75, 0.75, 0.75, 1), SIMD4(0, 0, 0, 1)])
        expectNoDifference(try output.raster(.rgba32).snapped(to: expected, within: 0.002), expected)
    }
}
