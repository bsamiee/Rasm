internal import CoreGraphics
@unsafe @preconcurrency internal import Metal
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.metal4) struct SurfaceLumaSensorTests {
    @Test func weighsLinearLuminanceByCoverageAndPreservesHighlights() async throws {
        let device = try MetalDevice.current
        let sensor = try SurfaceLumaSensor(device: device, maxAnalysisDimension: 1)
        let pixels: [SIMD4<Float16>] = [SIMD4(1, 0, 0, 1), SIMD4(0, 0.5, 0, 0.5), .zero]
        let mixed = try device.makeTexture(width: 3, height: 1, pixelFormat: .rgba16Float) { x, _ in pixels[x] }
        let weighted = try #require(try await sensor.measureLuminance(of: mixed, sampling: .exact))
        #expect(abs(weighted - (0.2126 + 0.7152 * 0.5) / 1.5) < 1e-4)

        let transparent = try device.makeTexture(width: 1, height: 1) { _, _ in SIMD4<UInt8>(0, 0, 0, 0) }
        #expect(try await sensor.measureLuminance(of: transparent) == nil)

        let highlights = try device.makeTexture(width: 3, height: 1, pixelFormat: .rgba16Float) { x, _ in x == 1 ? SIMD4<Float16>(0, 0, 0, 1) : SIMD4<Float16>(4, 4, 4, 1) }
        let bounded = try #require(try await sensor.measureLuminance(of: highlights))
        let exact = try #require(try await sensor.measureLuminance(of: highlights, sampling: .exact))
        #expect(abs(bounded - 4) < 1e-4)
        #expect(abs(exact - 8.0 / 3) < 1e-4)

        let gray = try CGImage.bitmap(width: 3, height: 1, fill: CGColor(srgbRed: 0.5, green: 0.5, blue: 0.5, alpha: 1))
        let linear = try #require(try await sensor.measureLuminance(of: gray))
        #expect(abs(linear - 0.214) < 0.005)
    }
}
