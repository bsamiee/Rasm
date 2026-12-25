internal import CustomDump
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Rendering

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct ImageConvolutionTests {
    @Test func blursAWideEdgeToTheIntegralOfItsGaussian() async throws {
        let device = try GPU.current.device
        let side = 256
        let sigma = 12.0
        let image = try device.texture(.rgba32, side, side) { x, _ in SIMD4(repeating: x < side / 2 ? 0 : 1) }
        _ = try await Renderer.shared(for: device).run(ImageConvolution.smooth(sigma, in: image, maximumReach: side))
        let expected = Raster(width: side, height: side) { x, _ in SIMD4<Float>(repeating: Float(0.5 * (1 + erf((Double(x - side / 2) + 0.5) / (sigma * 2.0.squareRoot()))))) }
        expectNoDifference(try image.raster(.rgba32).snapped(to: expected, within: 0.01), expected)
    }
}
