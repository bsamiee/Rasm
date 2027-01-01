internal import Fixtures
internal import Imaging
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GlyphMosaicTests {
    private let source: any MTLTexture

    init() throws { source = try GPU.current.coordinates(64, 48) }

    @Test func aPageKeepsItsGlyphsAfterTheirSheetLeftMemory() async throws {
        let ring = try FrameRing(device: source.device, depth: .double)
        let session = ComputeEffectSession(ring: ring)
        let page = GlyphMosaic(glyphs: .characters(" .oO@"), cell: 8)
        func shown() async throws -> Raster<SIMD4<Float16>> {
            try await ring.drawn(.rgba16, source.width, source.height) { output, graph throws(RenderingError) in
                try page.encode(EffectTextures(source: source, destination: output, session: session), in: EffectFrame(covering: output), into: &graph)
            }
        }
        let first = try await shown()
        (0..<16).forEach { index in _ = GlyphMosaic(glyphs: .characters("ab\(index)"), cell: 8).draw(in: EffectFrame(covering: source)) }
        let second = try await shown()
        #expect(Set(first.values).count > 2)
        #expect(second == first)
    }

    @Test func aPageWhoseReadingNamesNoGlyphIsRefusedEachTime() async throws {
        let page = GlyphMosaic(glyphs: .text(["a"], reading: [1]), cell: 8)
        await #expect(throws: RenderingError.unmet(.requiredInput)) { try await page.drawn(over: source, as: .rgba16) }
        await #expect(throws: RenderingError.unmet(.requiredInput)) { try await page.drawn(over: source, as: .rgba16) }
    }
}
