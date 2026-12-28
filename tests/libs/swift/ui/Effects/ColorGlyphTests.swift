internal import CoreGraphics
internal import CoreText
internal import Fixtures
internal import Foundation
internal import Rendering
internal import Testing
internal import simd

@testable internal import Effects

// --- [TESTS] ---------------------------------------------------------------------------

struct ColorGlyphTests {
    @Test(arguments: ["🎱", "🕶️", "🖤"]) func aDarkEmojiKeepsTheTonesItsFontDraws(_ emoji: String) throws {
        let font = CTFontCreateWithName("AppleColorEmoji" as CFString, 16, nil)
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: emoji, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
        let scale: CGFloat = 16
        let instances = try GlyphVisualization.instances(in: [(line: line, clipTransform: matrix_identity_float4x4)], source: emoji, color: .one, rasterScale: scale)
        let glyph = try #require(instances.first?.bitmap)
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

    @Test(arguments: [CGColorSpace.genericCMYK as String, CGColorSpace.extendedLinearGray as String]) func aColorGlyphRefusesASpaceWithoutRedGreenAndBlue(_ name: String) throws {
        let space = try #require(CGColorSpace(name: name as CFString))
        #expect(throws: RenderingError.self) { try GlyphVisualization.instances(in: [], source: "", color: .one, rasterColorSpace: space) }
    }
}
