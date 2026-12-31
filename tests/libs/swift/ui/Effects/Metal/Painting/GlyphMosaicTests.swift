internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GlyphMosaicTests {
    private static func picture() throws -> any MTLTexture { try GPU.current.device.texture(.rgba16, 64, 48) { x, y in SIMD4<Float16>(Float16(x) / 64, Float16(y) / 48, 0.5, 1) } }

    @Test func aPageKeepsItsGlyphsAfterTheirSheetLeftMemory() async throws {
        let source = try Self.picture()
        let ring = try FrameRing(device: source.device, depth: .double)
        let session = ComputeEffectSession(ring: ring)
        let page = GlyphMosaic(glyphs: .characters(" .oO@"), cell: 8)
        func shown() async throws -> Raster<SIMD4<Float16>> {
            let output = try source.device.output(.rgba16, source.width, source.height)
            _ = try await ring.submit { graph throws(RenderingError) in
                try page.encode(EffectTextures(source: source, destination: output, session: session), in: EffectFrame(covering: output), into: &graph)
            }.completion()
            return try output.raster(.rgba16)
        }
        let first = try await shown()
        (0..<16).forEach { index in _ = GlyphMosaic(glyphs: .characters("ab\(index)"), cell: 8).draw(in: EffectFrame(covering: source)) }
        let second = try await shown()
        #expect(Set(first.values).count > 2)
        #expect(second == first)
    }

    @Test func aPageWhoseReadingNamesNoGlyphIsRefusedEachTime() async throws {
        let source = try Self.picture()
        let page = GlyphMosaic(glyphs: .text(["a"], reading: [1]), cell: 8)
        await #expect(throws: RenderingError.unmet(.requiredInput)) { try await page.drawn(over: source, as: .rgba16) }
        await #expect(throws: RenderingError.unmet(.requiredInput)) { try await page.drawn(over: source, as: .rgba16) }
    }
}
