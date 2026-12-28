internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Imaging
internal import ImagingLayout
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import ShadingLayout
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct BlurTests {
    @Test func blursAWideEdgeToTheIntegralOfItsGaussian() async throws {
        let device = try GPU.current.device
        let side = 256
        let (sigma, softness) = (12.0, 0.3)
        let scene = try device.texture(.rgba32, side, side) { x, _ in SIMD4(repeating: x < side / 2 ? 0 : 1) }
        let picture = try device.output(.rgba32, side, side)
        let reach = Float(sigma / softness)
        let blur = imaging_blur(
            radius: packed_float2(x: reach, y: reach), angle: 0, opening: .even, softness: Float(softness), pupil: imaging_lens_pupil(), highlights: 0, steadiness: 0, edge: .clamp)
        let work = imaging_blur_work(blur: blur, frame: imaging_blur_frame(pixel: 1, reads: 256, primaries: .rec709, exact: 1))
        _ = try await Renderer.shared(for: device).run([.plan(work.plan(of: scene, into: picture))])
        let expected = Raster(width: side, height: side) { x, _ in SIMD4<Float>(repeating: Float(0.5 * (1 + erf((Double(x - side / 2) + 0.5) / (sigma * 2.0.squareRoot()))))) }
        expectNoDifference(try picture.raster(.rgba32).snapped(to: expected, within: 0.01), expected)
    }
}
