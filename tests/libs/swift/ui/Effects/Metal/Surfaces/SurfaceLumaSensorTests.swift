internal import CustomDump
internal import Fixtures
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct SurfaceLumaSensorTests {
    @Test(
        arguments: [([SIMD4(1, 0, 0, 1), SIMD4(0, 0.5, 0, 0.5), .zero], (0.2126 + 0.7152 * 0.5) / 1.5), ([SIMD4(4, 4, 4, 1), SIMD4(0, 0, 0, 1), SIMD4(4, 4, 4, 1)], 8.0 / 3), ([.zero, .zero], nil)]
            as [([SIMD4<Float>], Double?)]) func luminanceIsTheMeanOfWhatAPictureCovers(pixels: [SIMD4<Float>], mean: Double?) async throws
    {
        let device = try GPU.current.device
        let picture = try device.texture(.rgba16, pixels.count, 1) { x, _ in SIMD4<Float16>(pixels[x]) }
        let measured = try await SurfaceLumaSensor(device: device).measureLuminance(of: picture, sampling: .exact)
        expectNoDifference(measured.map { luminance in (luminance * 1e3).rounded() }, mean.map { luminance in (luminance * 1e3).rounded() })
    }

    @Test func aBoundedMeasurementOfARampIsWithinOneStepOfItsMean() async throws {
        let device = try GPU.current.device
        let ramp = try device.texture(.rgba16, 64, 1) { x, _ in
            let level = Float16(x) / 63
            return SIMD4(level, level, level, 1)
        }
        let measured = try #require(try await SurfaceLumaSensor(device: device, maxAnalysisDimension: 4).measureLuminance(of: ramp))
        #expect(abs(measured - 0.5) < 1.0 / 63)
    }
}
