internal import CoreGraphics
internal import CoreText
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

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.gpu) struct GlyphFieldTests {
    private let device: any MTLDevice

    init() throws { device = try GPU.current.device }

    private func expectOrder(_ field: GlyphField, differingFrom other: [GlyphField.Letter], sourceLocation: SourceLocation = #Testing::sourceLocation) async throws {
        func drawn(_ passes: [[GlyphField.Letter]]) async throws -> Raster<SIMD4<Float16>> {
            let target = try device.output(.rgba16, side, side)
            let draws = passes.enumerated().map { index, letters in
                var shown = field
                shown.letters = letters
                return shown.pass(into: target, load: index == 0 ? .clear : .load)
            }
            _ = try await Renderer.shared(for: device).run(draws)
            return try target.raster(.rgba16)
        }
        let together = try await drawn([field.letters])
        let apart = try await drawn(field.letters.map { [$0] })
        let changed = try await drawn([other])
        try together.expect(matches: apart, sourceLocation: sourceLocation)
        #expect(together != changed, sourceLocation: sourceLocation)
    }

    // --- [DRAWING]

    @Test func lettersOfTwoFieldsAreDrawnInTheirOwnOrderFromTheirOwnOutlines() async throws {
        func field(_ corners: [SIMD2<Float>], _ color: SIMD4<Float>) throws -> GlyphField {
            try GlyphField([(outline: GlyphOutline(contours: [polygon(corners)]), clipTransform: page())], color: color, on: device)
        }
        var triangles = try field([SIMD2(1, 1), SIMD2(13, 1), SIMD2(1, 13)], SIMD4(1, 0, 0, 0.5))
        let squares = try field([SIMD2(4, 4), SIMD2(12, 4), SIMD2(12, 12), SIMD2(4, 12)], SIMD4(0, 1, 0, 0.5))
        var moved = triangles.letters[0]
        moved.transform = page(shifted: SIMD2(2, 2))
        triangles.letters += squares.letters + [moved]
        try await expectOrder(triangles, differingFrom: [triangles.letters[0], moved, squares.letters[0]])
    }

    @Test func aColorLetterIsDrawnAtItsPlaceBetweenOutlines() async throws {
        let text = "I\u{1F5A4}I"
        let font = try #require(CTFontCreateUIFontForLanguage(.system, 6, nil))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        let field = try GlyphField(in: [(line: line, clipTransform: page(shifted: SIMD2(2, 4)))], source: text, color: SIMD4(1, 0, 0, 1), on: device)
        try #require(field.letters.map(\.rank) == [0, 1, 2])
        try await expectOrder(field, differingFrom: [field.letters[0], field.letters[2]])
    }

    @Test(arguments: ["x\u{301}", "🖤"]) func changingOnlyTheTransformKeepsTheTextAtItsCoreTextPosition(_ text: String) async throws {
        let font = try #require(CTFontCreateUIFontForLanguage(.system, CGFloat(side) / 2, nil))
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        var field = try GlyphField(in: [(line: line, clipTransform: page())], source: text, color: .one, on: device)
        let target = try device.output(.rgba16, side, side)
        func center(_ alpha: [Double]) throws -> Double {
            let weight = alpha.reduce(0, +)
            try #require(weight > 0)
            return alpha.enumerated().reduce(0) { sum, pixel in sum + Double(pixel.offset % side) * pixel.element } / weight
        }
        func compare(at shift: Int) async throws {
            let reference = try CGImage.drawn(width: side, height: side) { context in
                context.textPosition = CGPoint(x: CGFloat(shift), y: 4)
                CTLineDraw(line, context)
            }
            let expected = try center(Raster<SIMD4<UInt8>>(reference).values.map { Double($0.w) })
            field.letters.indices.forEach { index in field.letters[index].transform = page(shifted: SIMD2(Float(shift), 4)) }
            _ = try await Renderer.shared(for: device).run([field.pass(into: target, load: .clear)])
            let drawn = try center(target.raster(.rgba16).values.map { Double($0.w) })
            #expect(abs(expected - drawn) < 1)
        }
        try await compare(at: 1)
        try await compare(at: 4)
    }

    // --- [ATLASES]

    @Test func anAtlasHoldsTheDistanceToEachOutlineInATileOfItsOwn() async throws {
        let shapes: [[SIMD2<Float>]] = [[SIMD2(0, 0), SIMD2(8, 0), SIMD2(8, 8), SIMD2(0, 8)], [SIMD2(0, 0), SIMD2(8, 0), SIMD2(0, 8)]]
        let outlines = shapes.map { GlyphOutline(contours: [polygon($0)]) }
        let glyphs = outlines + [outlines[0]]
        let columns = outlines.count
        let (atlas, pass) = try GlyphAtlas.build(glyphs, tile: SIMD2(repeating: UInt16(side)), columns: UInt16(columns), distanceRange: 2, on: device)
        let copy = try device.output(.rgba16, side * columns, side * ((glyphs.count - 1) / columns + 1))
        _ = try await Renderer.shared(for: device).run([pass, .copy(from: atlas.texture, to: copy)])
        let texels = try copy.raster(.rgba16)
        func tile(_ index: Int) -> Raster<SIMD4<Float16>> {
            let (row, column) = index.quotientAndRemainder(dividingBy: columns)
            return Raster(width: side, height: side) { x, y in texels[x + side * column, y + side * row] }
        }
        #expect(atlas.glyphCount == glyphs.count)
        let square = tile(0)
        try tile(2).expect(matches: square)
        #expect(tile(1) != square)
        #expect(square[side / 2, side / 2].w < 0)
        #expect(square[0, 0].w > 0)
        #expect(throws: RenderingError.unmet(.parameters)) { try GlyphAtlas.build(outlines, tile: SIMD2(6, 6), columns: UInt16(columns), distanceRange: 2, on: device) }
    }
}
