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

    @Test(arguments: [(false, Float(0.65)), (true, Float(0.25))]) func addsTheDetailOfAPictureToASmallerEstimate(isDenoised: Bool, speck: Float) async throws {
        let device = try GPU.current.device
        let gray = { (value: Float) in SIMD4<Float>(value, value, value, 1) }
        let source = try device.texture(.rgba32, 8, 8) { x, y in gray(x == 4 && y == 4 ? 0.9 : 0.5) }
        let reference = try device.texture(.rgba32, 2, 2) { _, _ in gray(0.5) }
        let estimate = try device.texture(.rgba32, 2, 2) { _, _ in gray(0.25) }
        let output = try device.output(.rgba32, 8, 8)
        _ = try await Renderer.shared(for: device).run([ImageConvolution.restoringDetail(of: source, from: reference, to: estimate, into: output, isDenoised: isDenoised)])
        let pixels = try output.raster(.rgba32)
        expectNoDifference([pixels[4, 4], pixels[0, 0]].map { pixel in pixel.x }.map { value in (value * 1_000).rounded() / 1_000 }, [speck, 0.25])
    }
}
