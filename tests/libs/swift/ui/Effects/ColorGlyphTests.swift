internal import CoreGraphics
internal import CoreText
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
        let space = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let format = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
        let direct = unsafe CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4, space: space, bitmapInfo: format)
        let context = try #require(direct)
        context.scaleBy(x: scale, y: scale)
        context.translateBy(x: -CGFloat(glyph.bounds.x), y: -CGFloat(glyph.bounds.y))
        CTLineDraw(line, context)
        let data = unsafe context.data
        let drawn = try unsafe #require(unsafe data)
        let codes = unsafe Array(UnsafeBufferPointer(start: drawn.assumingMemoryBound(to: SIMD4<UInt8>.self), count: width * height))
        let code = { (light: Float) -> Float in 255 * (light <= 0.0031308 ? 12.92 * max(0, light) : 1.055 * pow(light, 1 / 2.4) - 0.055) }
        let isEven = { (index: Int) -> Bool in
            let around = (-2...2).flatMap { row in (-2...2).map { column in index + row * width + column } }.filter(codes.indices.contains).map { near in codes[near] }
            let (least, most) = (around.reduce(codes[index], pointwiseMin), around.reduce(codes[index], pointwiseMax))
            return least.w == .max && (most &- least).max() <= 2
        }
        let errors = codes.indices.filter(isEven).flatMap { index -> [Float] in
            (0..<3).map { channel in abs(code(Float(glyph.pixels[index][channel])) - Float(codes[index][channel])) }
        }
        let largest = try #require(errors.max(), "No area of the emoji is even")
        #expect(largest < 2)
    }

    @Test(arguments: [CGColorSpace.genericCMYK as String, CGColorSpace.extendedLinearGray as String]) func aColorGlyphRefusesASpaceWithoutRedGreenAndBlue(_ name: String) throws {
        let space = try #require(CGColorSpace(name: name as CFString))
        #expect(throws: RenderingError.self) { try GlyphVisualization.instances(in: [], source: "", color: .one, rasterColorSpace: space) }
    }
}
