internal import CoreGraphics
internal import CoreText
internal import CustomDump
internal import Fixtures
internal import Foundation
internal import Rendering
internal import Testing
internal import simd

@testable internal import Vector

// --- [TESTS] ---------------------------------------------------------------------------

struct GlyphFieldTests {
    private static func line(_ text: String) throws -> CTLine {
        let font = try #require(CTFontCreateUIFontForLanguage(.system, 16, nil))
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
    }

    // --- [BITMAPS]

    private static func bitmap(_ glyph: GlyphField.Shaped) -> GlyphField.Bitmap? { if case .bitmap(let image) = glyph.shape { image } else { nil } }

    @Test(arguments: ["🎱", "🕶️", "🖤"]) func aDarkEmojiKeepsTheTonesItsFontDraws(_ emoji: String) throws {
        let line = try Self.line(emoji)
        let scale: CGFloat = 16
        let shaped = try GlyphField.shaped(in: [(line: line, clipTransform: matrix_identity_float4x4)], source: emoji, color: .one, rasterScale: scale)
        let glyph = try #require(shaped.first.flatMap(Self.bitmap))
        let (width, height) = (Int(glyph.size.x), Int(glyph.size.y))
        let image = try CGImage.drawn(width: width, height: height) { context in
            context.scaleBy(x: scale, y: scale)
            context.translateBy(x: -CGFloat(glyph.bounds.x), y: -CGFloat(glyph.bounds.y))
            CTLineDraw(line, context)
        }
        let codes = try Raster<SIMD4<UInt8>>(image).values
        let code = { (light: Float) -> Float in 255 * (light <= 0.0031308 ? 12.92 * max(0, light) : 1.055 * pow(light, 1 / 2.4) - 0.055) }
        let isEven = { (index: Int) -> Bool in
            let (y, x) = index.quotientAndRemainder(dividingBy: width)
            let columns = (x - 2...x + 2).clamped(to: 0...(width - 1))
            let rows = (y - 2...y + 2).clamped(to: 0...(height - 1))
            let neighbors = rows.lazy.flatMap { row in columns.lazy.map { codes[row * width + $0] } }
            let (least, most) = neighbors.reduce((codes[index], codes[index])) { bounds, pixel in (pointwiseMin(bounds.0, pixel), pointwiseMax(bounds.1, pixel)) }
            return least.w == .max && most.maximumDifference(from: least) <= 2
        }
        let errors = codes.indices.lazy.filter(isEven).flatMap { index in (0..<3).lazy.map { channel in abs(code(Float(glyph.pixels[index][channel])) - Float(codes[index][channel])) } }
        let largest = try #require(errors.max(), "No area of the emoji is even")
        #expect(largest < 2)
    }

    // --- [CLUSTERS]

    @Test(
        arguments: [([[1, 4], [2]], [1: 0, 2: 1, 4: 0]), ([[1, 4], [2], [2, 4]], [1: 0, 2: 0, 4: 0]), ([[0, 1, 8, 9], [6, 5, 4], [], [8, 8]], [0: 0, 1: 0, 4: 1, 5: 1, 6: 1, 8: 0, 9: 0])]
            as [([[Int]], [Int: Int])]) func groupsThatShareACharacterTakeOneRankByTheirEarliest(groups: [[Int]], ranks: [Int: Int])
    { expectNoDifference(GlyphField.ranks(groups), ranks) }

    @Test(arguments: [("AB", "AB", [0, 1]), ("x\u{301}y", "x\u{301}y", [0, 1]), ("AB", "", [nil, nil])] as [(String, String, [Int?])]) func aCharacterIsOneShapeHoweverManyGlyphsDrawIt(
        drawn: String, source: String, ranks: [Int?]
    ) throws { expectNoDifference(try GlyphField.shaped(in: [(line: Self.line(drawn), clipTransform: matrix_identity_float4x4)], source: source, color: .one).map(\.rank), ranks) }

    // --- [TEXELS]

    @Test(arguments: [(96, .success(0)), (95, .failure(.unmet(.capacity(6, limit: 5))))] as [(Int, Result<Int, RenderingError>)]) func picturesTakeTheirTexelsFromOneBudget(
        budget: Int, left: Result<Int, RenderingError>
    ) throws {
        let space = try #require(CGColorSpace(name: CGColorSpace.extendedLinearSRGB))
        var remaining = budget
        let first = try GlyphField.bitmap(in: CGRect(x: 0, y: 0, width: 2, height: 3), scale: 2, space: space, remaining: &remaining) { _ in }
        #expect(first.size == SIMD2(6, 8))
        #expect(remaining == budget - 48)
        let second = Result { () throws(RenderingError) in
            _ = try GlyphField.bitmap(in: CGRect(x: 4, y: 0, width: 2, height: 3), scale: 2, space: space, remaining: &remaining) { _ in }
            return remaining
        }
        #expect(second == left)
    }

    @Test func theLinesOfAFieldShareItsTexels() throws {
        let lines = try ["🎱", "🖤"].map { emoji in (line: try Self.line(emoji), clipTransform: matrix_identity_float4x4) }
        let sizes = try GlyphField.shaped(in: lines, source: "", color: .one).compactMap { Self.bitmap($0)?.size }
        let texels = sizes.reduce(0) { sum, size in sum + Int(size.x * size.y) }
        let last = try #require(sizes.last)
        #expect(sizes.count == lines.count)
        #expect(try GlyphField.shaped(in: lines, source: "", color: .one, texelLimit: texels).count == lines.count)
        #expect(throws: RenderingError.unmet(.capacity(Int(last.x), limit: Int((last.x * last.y - 1) / last.y)))) { try GlyphField.shaped(in: lines, source: "", color: .one, texelLimit: texels - 1) }
    }

    // --- [REFUSALS]

    @Test(arguments: [CGColorSpace.genericCMYK as String, CGColorSpace.extendedLinearGray as String]) func aColorGlyphRefusesASpaceWithoutRedGreenAndBlue(_ name: String) throws {
        let space = try #require(CGColorSpace(name: name as CFString))
        #expect(throws: RenderingError.unmet(.parameters)) { try GlyphField.shaped(in: [], source: "", color: .one, rasterColorSpace: space) }
    }
}
