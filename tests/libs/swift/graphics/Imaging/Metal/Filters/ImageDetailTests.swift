internal import CustomDump
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageDetailTests {
    @Test(arguments: [(false, Float(0.65)), (true, Float(0.25))]) func addsTheDetailOfAPictureToASmallerEstimate(isDenoised: Bool, speck: Float) async throws {
        let device = try GPU.current.device
        let gray = { (value: Float) in SIMD4<Float>(value, value, value, 1) }
        let source = try device.texture(.rgba32, 8, 8) { x, y in gray(x == 4 && y == 4 ? 0.9 : 0.5) }
        let reference = try device.texture(.rgba32, 2, 2) { _, _ in gray(0.5) }
        let estimate = try device.texture(.rgba32, 2, 2) { _, _ in gray(0.25) }
        let output = try device.output(.rgba32, 8, 8)
        _ = try await Renderer.shared(for: device).run([.plan(imaging_detail(isDenoised: isDenoised).plan(of: source, from: reference, to: estimate, into: output))])
        let pixels = try output.raster(.rgba32)
        expectNoDifference([pixels[4, 4], pixels[0, 0]].map(\.x).map { value in (value * 1_000).rounded() / 1_000 }, [speck, 0.25])
    }
}
