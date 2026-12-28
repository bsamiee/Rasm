internal import CoreGraphics
internal import CustomDump
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct EffectLimitTests {
    @Test func aLimitReadsTheCropAndChannelOfItsPictureAndKeepsItsFloor() async throws {
        let device = try GPU.current.device
        let source = try device.texture(.rgba32, 2, 1) { _, _ in SIMD4<Float>.one }
        let mask = try device.texture(.rgba8, 4, 1) { x, _ in SIMD4(0, [255, 0, 255, 0][x], 255, 255) }
        let output = try device.output(.rgba32, 2, 1)
        var picture = FieldPicture.texture(mask)
        picture.region = CGRect(x: 1, y: 0, width: 2, height: 1)
        let effect = Grade([.fill(.black)]).limited(to: .picture(picture, lane: .y), least: 0.25)
        _ = try await FrameRing(device: device, depth: .double).submit { graph throws(RenderingError) in
            try effect.encode(EffectTextures(source: source, destination: output, session: ComputeEffectSession(device: device)), in: EffectFrame(covering: output), into: &graph)
        }.completion()
        let expected = Raster(width: 2, height: 1, values: [SIMD4<Float>(0.75, 0.75, 0.75, 1), SIMD4(0, 0, 0, 1)])
        expectNoDifference(try output.raster(.rgba32).snapped(to: expected, within: 0.002), expected)
    }
}
