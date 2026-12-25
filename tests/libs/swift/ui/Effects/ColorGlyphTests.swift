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
        let scale: CGFloat = 4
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
        let strays = codes.indices.filter { index in codes[index].w == .max }.flatMap { index -> [Float] in
            let around = (-1...1).flatMap { row in (-1...1).map { column in index + row * width + column } }.filter(codes.indices.contains).map { near in codes[near] }
            let (least, most) = (around.reduce(codes[index], pointwiseMin), around.reduce(codes[index], pointwiseMax))
            return (0..<3).map { channel in
                let read = code(Float(glyph.pixels[index][channel]))
                return max(Float(least[channel]) - read, read - Float(most[channel]))
            }
        }
        let largest = try #require(strays.max())
        #expect(largest <= 2)
    }

    @Test(arguments: [CGColorSpace.genericCMYK as String, CGColorSpace.extendedLinearGray as String]) func aColorGlyphRefusesASpaceWithoutRedGreenAndBlue(_ name: String) throws {
        let space = try #require(CGColorSpace(name: name as CFString))
        #expect(throws: RenderingError.self) { try GlyphVisualization.instances(in: [], source: "", color: .one, rasterColorSpace: space) }
    }
}
