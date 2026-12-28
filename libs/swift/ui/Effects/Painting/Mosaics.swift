internal import Color
internal import Containers
public import CoreGraphics
internal import CoreText
internal import EffectsLayout
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
@unsafe @preconcurrency internal import MetalKit
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Mosaic: RenderedEffect {
    public var block: EffectLength = .share(24 / 1080)
    public var bevel: EffectLength = 0
    public var joint: EffectLength = 0
    public var grout: Color = .black
    public var light: Angle = .degrees(-45)

    public var authoredColors: Set<Color> { [grout] }

    private func setting(grout: SIMD4<Float>, in frame: EffectFrame) -> imaging_mosaic_setting {
        imaging_mosaic_setting(grout: grout, joint: frame.share(of: joint), bevel: frame.share(of: bevel), from: light.direction)
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (grout, cell) = (frame.context.resolveRGBA(grout), frame.cell(block))
        return EffectDraw(PictureFunction.mosaic, effect_mosaic(block: cell, setting: setting(grout: grout, in: frame)), colors: [grout], reach: frame.reach(of: cell))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let grout = EffectContext.convertLinearDisplayP3(frame.context.resolveRGBA(grout), to: frame.context.working(for: source))
        let work = imaging_mosaic(piece: SIMD2(repeating: frame.share(of: .points(Double(frame.cell(block))))), setting: setting(grout: grout, in: frame))
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(work.plan(of: input, into: output))]
        }
    }
}

@MemberwiseInit(.public) public struct GlyphMosaic: RenderedEffect {
    private static let side = 32
    private static let sheets = Mutex(BoundedCache<String, CGImage>(capacity: 16))

    public var cell: EffectLength = .share(1 / 29)
    public var characters: String = " .:-=+*#%@"
    public var foregroundTint: Color? = nil
    public var tintOpacity: Double = 0.35
    public var background: Color? = .black.opacity(0.65)
    public var followEdges: Double = 0

    public var authoredColors: Set<Color> { .stated(foregroundTint, background) }

    private var follow: Float { Float(min(max(followEdges, 0), 1)) }

    private func colors(in context: EffectContext) -> [SIMD4<Float>] {
        [foregroundTint.map { tint in context.resolveColor(tint, fallback: \.accent, opacity: min(max(tintOpacity, 0), 1)) } ?? .one, background.map(context.resolveRGBA) ?? .zero]
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let pitch = frame.cell(cell)
        return EffectDraw(
            PictureFunction.glyphs, effect_glyph_mosaic(pitch: pitch, follow: follow, tinted: foregroundTint == nil ? 0 : 1), colors: colors(in: frame.context),
            images: [sheet.map { sheet in Image(decorative: sheet, scale: 1) }], reach: frame.reach(of: pitch, turned: follow > 0))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let sheet: CGImage
        switch self.sheet {
        case let drawn?: sheet = drawn
        case nil: throw .unmet(.requiredInput)
        }
        let glyphs = try textures.session.resources(of: Self.self, for: characters, in: graph) { allocator throws(RenderingError) -> any MTLTexture in
            let texture = try RenderingError.bridging(as: RenderingError.renderFailed) {
                try MTKTextureLoader(device: textures.session.device).newTexture(cgImage: sheet, options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
            }
            allocator.track(texture)
            return texture
        }
        let working = frame.context.working(for: source)
        let inks = colors(in: frame.context).map { color in EffectContext.convertLinearDisplayP3(color, to: working) }
        let page = imaging_glyph_page(
            text: inks[0], paper: inks[1], luminance: .init(working.gamut.luminanceWeights), coloring: foregroundTint == nil ? .glyph_coloring_code_input : .glyph_coloring_code_text,
            cell: SIMD2(repeating: frame.share(of: .points(Double(frame.cell(cell))))), areas: 1, shaping: 0, evenness: 1, follow: follow)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, _ throws(RenderingError) in [.plan(page.plan(of: input, setting: glyphs.width / glyphs.height, from: glyphs, side: glyphs.height, into: output))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GlyphMosaic {
    private var sheet: CGImage? {
        Self.sheets.withLock { sheets in sheets[characters] }
            ?? Self.drawn(characters).map { drawn in
                _ = Self.sheets.withLock { sheets in sheets.insert(drawn, forKey: characters) }
                return drawn
            }
    }

    private static func drawn(_ characters: String) -> CGImage? {
        let width = CGFloat(side)
        let space = CGColorSpaceCreateDeviceRGB()
        let format = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
        func canvas(_ count: Int) -> CGContext? { unsafe CGContext(data: nil, width: side * count, height: side, bitsPerComponent: UInt8.bitWidth, bytesPerRow: 0, space: space, bitmapInfo: format) }
        func ink(on canvas: CGContext) -> Int {
            unsafe canvas.data.map { base in
                let bytes = unsafe base.assumingMemoryBound(to: UInt8.self)
                return (0..<side * side).reduce(0) { total, texel in total + Int(unsafe bytes[texel / side * canvas.bytesPerRow + 4 * (texel % side) + 3]) }
            } ?? 0
        }
        let font = CTFont(.userFixedPitch, size: width * 0.9)
        let tiles = characters.utf16.compactMap { code -> (image: CGImage, ink: Int)? in
            canvas(1).flatMap { canvas in
                var (character, glyph) = (code, CGGlyph.zero)
                let isPresent = unsafe CTFontGetGlyphsForCharacters(font, &character, &glyph, 1)
                (isPresent ? CTFontCreatePathForGlyph(font, glyph, nil) : nil).map { shape in
                    let bounds = shape.boundingBoxOfPath
                    canvas.translateBy(x: width / 2 - bounds.midX, y: width / 2 - bounds.midY)
                    canvas.setFillColor(CGColor(gray: 1, alpha: 1))
                    canvas.addPath(shape)
                    canvas.fillPath()
                }
                return canvas.makeImage().map { image in (image, ink(on: canvas)) }
            }
        }.sorted { left, right in left.ink < right.ink }
        return tiles.isEmpty
            ? nil
            : canvas(tiles.count).flatMap { sheet in
                tiles.enumerated().forEach { index, tile in sheet.draw(tile.image, in: CGRect(x: CGFloat(index) * width, y: 0, width: width, height: width)) }
                return sheet.makeImage()
            }
    }
}

extension EffectFrame {
    fileprivate var shortSide: Double { Double(max(context.pixelLength, min(bounds.width, bounds.height))) }

    fileprivate func cell(_ length: EffectLength) -> Float { Float(max(Double(context.pixelLength), points(length))) }

    fileprivate func share(of length: EffectLength) -> Float { Float(max(0, points(length)) / shortSide) }

    fileprivate func reach(of cell: Float, turned: Bool = false) -> CGSize {
        let size = SIMD2(Float(bounds.width), Float(bounds.height))
        let reach = size / pointwiseMax((size / cell).rounded(.toNearestOrEven), .one) * (turned ? 1.5 : 1)
        return CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y))
    }
}

extension SurfaceEffect where Self == Mosaic { public static var mosaic: Self { Self() } }
extension SurfaceEffect where Self == GlyphMosaic { public static var glyphMosaic: Self { Self() } }
