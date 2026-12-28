internal import CustomDump
internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct TextureUploadTests {
    @Test func paddedRowsReachTheirRegionAndNoTexelBesideIt() async throws {
        let device = try GPU.current.device
        let untouched = SIMD4<UInt8>(1, 2, 3, 255)
        let target = try device.texture(.rgba8, 7, 5) { _, _ in untouched }
        let copied = try device.output(.rgba8, 7, 5)
        let rows = Raster<SIMD4<UInt8>>(width: 5, height: 2) { x, y in x < 3 ? SIMD4<UInt8>(UInt8(20 + x), UInt8(30 * y), 0, 255) : SIMD4<UInt8>(repeating: .max) }
        let texels = rows.values
        let upload = try Pass.upload(texels.span.bytes, bytesPerRow: rows.width * MemoryLayout<SIMD4<UInt8>>.stride, to: target, region: MTLRegionMake2D(2, 1, 3, 2))
        _ = try await Renderer.shared(for: device).run([upload, .copy(from: target, to: copied)])
        expectNoDifference(try copied.raster(.rgba8), Raster(width: 7, height: 5) { x, y in 2..<5 ~= x && 1..<3 ~= y ? rows[x - 2, y - 1] : untouched })
    }

    @Test(arguments: [(2, 12, .region), (1, 11, .capacity(12, limit: 11))] as [(Int, Int, RenderingError.Requirement)]) func threePixelsAreRefusedPastTheEdgeOrTheirBytes(
        x: Int, byteCount: Int, requirement: RenderingError.Requirement
    ) throws {
        let target = try GPU.current.device.output(.rgba8, 4, 1)
        let bytes = [UInt8](repeating: 0, count: byteCount)
        #expect(throws: RenderingError.unmet(requirement)) { _ = try Pass.upload(bytes.span.bytes, bytesPerRow: 12, to: target, region: MTLRegionMake2D(x, 0, 3, 1)) }
    }
}
