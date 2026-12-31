internal import CoreText
internal import CustomDump
internal import Fixtures
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import Rendering
internal import TestSupport
internal import Testing
internal import Vector
internal import simd

// --- [FIXTURES] ------------------------------------------------------------------------

private let side = 16

private func page(shifted shift: SIMD2<Float> = .zero) -> simd_float4x4 {
    let scale = 2 / Float(side)
    return simd_float4x4(columns: (SIMD4(scale, 0, 0, 0), SIMD4(0, scale, 0, 0), SIMD4(0, 0, 1, 0), SIMD4(scale * shift.x - 1, scale * shift.y - 1, 0, 1)))
}

private func field(_ corners: [SIMD2<Float>], _ color: SIMD4<Float>, on device: any MTLDevice) throws -> GlyphField {
    let outline = GlyphOutline(contours: [zip(corners, corners.dropFirst() + corners.prefix(1)).map { start, end in .line(start, end) }])
    return try GlyphField([(outline: outline, clipTransform: page())], color: color, on: device)
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GlyphFieldTests {

    // --- [DRAWING]

    @Test func lettersOfTwoFieldsAreDrawnInTheirOwnOrderFromTheirOwnOutlines() async throws {
        let device = try GPU.current.device
        let triangles = try field([SIMD2(1, 1), SIMD2(13, 1), SIMD2(1, 13)], SIMD4(1, 0, 0, 0.5), on: device)
        let squares = try field([SIMD2(4, 4), SIMD2(12, 4), SIMD2(12, 12), SIMD2(4, 12)], SIMD4(0, 1, 0, 0.5), on: device)
        var moved = triangles.letters[0]
        moved.transform = page(shifted: SIMD2(2, 2))
        func drawn(_ passes: [[GlyphField.Letter]]) async throws -> Raster<SIMD4<Float16>> {
            let target = try device.output(.rgba16, side, side)
            _ = try await Renderer.shared(for: device).run(
                passes.enumerated().map { index, letters in
                    var field = triangles
                    field.letters = letters
                    return field.pass(into: target, load: index == 0 ? .clear : .load)
                })
            return try target.raster(.rgba16)
        }
        let letters = [triangles.letters[0], squares.letters[0], moved]
        let together = try await drawn([letters])
        let apart = try await drawn(letters.map { letter in [letter] })
        let grouped = try await drawn([[letters[0], letters[2], letters[1]]])
        expectNoDifference(together, apart)
        #expect(together != grouped)
    }

    @Test func aColorLetterIsDrawnAtItsPlaceBetweenOutlines() async throws {
        let device = try GPU.current.device
        let text = "I\u{1F5A4}I"
        let font = CTFontCreateWithName("Helvetica" as CFString, 6, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        let field = try GlyphField(in: [(line: line, clipTransform: page(shifted: SIMD2(2, 4)))], source: text, color: SIMD4(1, 0, 0, 1), on: device)
        try #require(field.letters.map(\.rank) == [0, 1, 2])
        func drawn(_ passes: [[GlyphField.Letter]]) async throws -> Raster<SIMD4<Float16>> {
            let target = try device.output(.rgba16, side, side)
            _ = try await Renderer.shared(for: device).run(
                passes.enumerated().map { index, letters in
                    var shown = field
                    shown.letters = letters
                    return shown.pass(into: target, load: index == 0 ? .clear : .load)
                })
            return try target.raster(.rgba16)
        }
        let together = try await drawn([field.letters])
        let apart = try await drawn(field.letters.map { letter in [letter] })
        let plain = try await drawn([[field.letters[0], field.letters[2]]])
        expectNoDifference(together, apart)
        #expect(together != plain)
    }

    // --- [ATLASES]

    @Test func anAtlasHoldsTheDistanceToEachOutlineInATileOfItsOwn() async throws {
        let device = try GPU.current.device
        let shapes: [[SIMD2<Float>]] = [[SIMD2(0, 0), SIMD2(8, 0), SIMD2(8, 8), SIMD2(0, 8)], [SIMD2(0, 0), SIMD2(8, 0), SIMD2(0, 8)]]
        let outlines = shapes.map { corners in GlyphOutline(contours: [zip(corners, corners.dropFirst() + corners.prefix(1)).map { start, end in .line(start, end) }]) }
        let (atlas, pass) = try GlyphAtlas.build([outlines[0], outlines[1], outlines[0]], tile: SIMD2(16, 16), columns: 2, distanceRange: 2, on: device)
        let copy = try device.output(.rgba16, 32, 32)
        _ = try await Renderer.shared(for: device).run([pass, .copy(from: atlas.texture, to: copy)])
        let texels = try copy.raster(.rgba16)
        func tile(_ index: Int) -> Raster<SIMD4<Float16>> { Raster(width: 16, height: 16) { x, y in texels[x + 16 * (index % 2), y + 16 * (index / 2)] } }
        #expect(atlas.glyphCount == 3)
        expectNoDifference(tile(2), tile(0))
        #expect(tile(1) != tile(0))
        #expect(tile(0)[8, 8].w < 0)
        #expect(tile(0)[0, 0].w > 0)
        #expect(throws: RenderingError.unmet(.parameters)) { try GlyphAtlas.build(outlines, tile: SIMD2(6, 6), columns: 2, distanceRange: 2, on: device) }
    }
}
