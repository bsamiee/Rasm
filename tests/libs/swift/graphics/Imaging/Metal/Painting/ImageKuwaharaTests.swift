internal import Containers
internal import CustomDump
internal import Fixtures
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageKuwaharaTests {
    @Test func keepsTheEdgeOfThePictureInPaintOfAReducedSize() async throws {
        let device = try GPU.current.device
        let side = 256
        let source = try device.texture(.rgba32, side, side) { x, _ in x < side / 2 ? SIMD4(0.8, 0.2, 0.1, 1) : SIMD4(0.1, 0.2, 0.8, 1) }
        let output = try device.output(.rgba32, side, side)
        let brush = imaging_kuwahara.anisotropic.with { brush in (brush.radius, brush.uniformity) = (24 / Float(side), 2 / Float(side)) }
        _ = try await Renderer.shared(for: device).run([.plan(brush.plan(of: source, into: output))])
        let expected = try source.raster(.rgba32)
        expectNoDifference(try output.raster(.rgba32).snapped(to: expected, within: 0.02), expected)
    }
}
