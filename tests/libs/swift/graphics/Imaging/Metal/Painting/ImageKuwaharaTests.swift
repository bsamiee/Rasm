internal import CustomDump
internal import Fixtures
internal import Imaging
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
        _ = try await Renderer.shared(for: device).run(ImageKuwahara.sectors(radius: 24, uniformity: 2, sharpness: 8, eccentricity: 1).passes(from: source, into: output))
        let expected = try source.raster(.rgba32)
        expectNoDifference(try output.raster(.rgba32).snapped(to: expected, within: 0.02), expected)
    }

    @Test func laysStrokesOnlyWhereThePictureHasADirection() async throws {
        let device = try GPU.current.device
        let renderer = try Renderer.shared(for: device)
        let side = 64
        let striped = try device.texture(.rgba32, side, side) { x, _ in SIMD4(SIMD3(repeating: (x / 4).isMultiple(of: 2) ? 0.4 : 0.6), 1) }
        let flat = try device.texture(.rgba32, side, side) { _, _ in SIMD4(0.5, 0.5, 0.5, 1) }
        func painted(_ source: any MTLTexture, impasto: Float) async throws -> Raster<SIMD4<Float>> {
            let output = try device.output(.rgba32, side, side)
            _ = try await renderer.run(ImageKuwahara.sectors(radius: 4, uniformity: 2, sharpness: 8, eccentricity: 1, impasto: impasto).passes(from: source, into: output))
            return try output.raster(.rgba32)
        }
        let (smooth, stroked) = try await (painted(striped, impasto: 0), painted(striped, impasto: 1))
        #expect(stroked.snapped(to: smooth, within: 0.01) != smooth)
        let still = try await painted(flat, impasto: 1)
        expectNoDifference(still.snapped(to: try flat.raster(.rgba32), within: 0.001), try flat.raster(.rgba32))
    }
}
