internal import Color
internal import Containers
internal import CoreGraphics
internal import CoreText
internal import Encoding
internal import Foundation
public import Imaging
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
@unsafe @preconcurrency internal import MetalKit
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Mosaic: RenderedEffect, Simulated {
    public var work: imaging_mosaic = .regulatum
    public var block: EffectLength? = nil
    public var joint: EffectLength? = nil
    public var bevel: EffectLength? = nil
    public var grout: EffectColor? = nil
    public var laid: [imaging_mosaic_role: FieldPicture] = [:]
    public var guides: RowGuides = RowGuides()

    public var clock: SimulationClock { guides.clock }
    public var drivers: EffectDriver { guides.drivers }

    private var joints: EffectColor { grout ?? .light(work.setting.grout, opacity: work.setting.covering) }

    public var authoredColors: [EffectColor] { [joints] }

    private func placed(in grout: SIMD4<Float>, over frame: EffectFrame) -> imaging_mosaic {
        var placed = work
        placed.size = max(frame.share(of: block) ?? work.size, frame.pixelShare)
        (placed.setting.joint, placed.setting.bevel) = (frame.share(of: joint) ?? work.setting.joint, frame.share(of: bevel) ?? work.setting.bevel)
        (placed.setting.grout, placed.setting.covering) = (.init(x: grout.x, y: grout.y, z: grout.z), grout.w)
        return placed
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let grout = joints.displayP3(in: frame.context)
        let placed = placed(in: grout, over: frame)
        let isGrid = placed.arrangement == .lattice && laid.isEmpty && placed.cuts.scatter == 0 && placed.cuts.wander == 0
        return EffectDraw(placed, colors: [grout], reach: frame.reach(of: placed.held.size, proportion: placed.held.proportion), refusal: isGrid ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let working = frame.context.working(for: source)
        let placed = placed(in: frame.context.straight(joints, in: working), over: frame).held
        let held = try self.laid.map { role, picture throws(RenderingError) -> (imaging_mosaic_role, (any MTLTexture)?) in
            let numbers = picture.holding(.data)
            return switch role {
            case .detail, .edges: (role, try graph.texture(laying: numbers, over: textures, in: frame))
            case .drawing, .pieces: (role, try graph.texture(laying: numbers, sampling: .nearest, over: textures, in: frame))
            case .glasses, .borders, .colors: (role, try graph.texture(of: picture, as: metal_pixel_encoding(space: working, alpha: .straight), over: textures, in: frame))
            default: (role, try graph.texture(of: numbers, over: textures, in: frame))
            }
        }
        let laid = Dictionary(uniqueKeysWithValues: held).compactMapValues(\.self)
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in
            try guides.passes(Self.self, for: (input.pixelFormat, placed.size, placed.proportion), of: input, into: output, by: textures, in: frame, into: &graph) { step, led, shown, stream in
                var placed = placed
                placed.course = guides.course(work.course, at: step)
                return placed.plan(of: input, led: led, reading: laid, into: shown, on: stream, step: stream.map { _ in step.index })
            }
        }
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct GlyphMosaic: RenderedEffect, Simulated {
    public enum Glyphs: Hashable, Sendable {
        case text([String], font: String? = nil)
        case shapes([Path])

        public func hash(into hasher: inout Hasher) {
            switch self {
            case .text(let text, let font):
                hasher.combine(text)
                hasher.combine(font)
            case .shapes(let shapes): hasher.combine(shapes.count)
            }
        }
    }

    fileprivate struct Sheet: Hashable, Sendable {
        struct Drawn: Sendable {
            let image: CGImage
            let count: Int
        }

        private static let known = Mutex(BoundedCache<Self, Drawn?>(capacity: 16))

        let glyphs: Glyphs
        let side: Int

        var drawn: Drawn? { Self.known.value(forKey: self) { draw() } }
    }

    public var page: imaging_glyph_page = .terminal
    public var glyphs: Glyphs = .characters(" .:-=+*#%@")
    public var cell: EffectLength? = nil
    public var text: EffectColor? = nil
    public var paper: EffectColor? = nil
    public var guides: RowGuides = RowGuides()

    public var clock: SimulationClock { guides.clock }
    public var drivers: EffectDriver { guides.drivers }

    private var colors: [EffectColor] { [text ?? .light(page.text, opacity: page.inking), paper ?? .light(page.paper, opacity: page.covering)] }

    public var authoredColors: [EffectColor] { colors }

    private func size(over frame: EffectFrame) -> Float { max(frame.share(of: cell) ?? page.size, frame.pixelShare) }

    private func sheet(over frame: EffectFrame) -> Sheet {
        let pixels = size(over: frame) * max(1, page.aspect) / frame.pixelShare
        return Sheet(glyphs: glyphs, side: 1 << Int(min(max(log2(pixels).rounded(.up), 5), 8)))
    }

    private func placed(in inks: [SIMD4<Float>], setting sheet: Sheet, over frame: EffectFrame) -> imaging_glyph_page {
        var placed = page
        (placed.text, placed.inking) = (.init(x: inks[0].x, y: inks[0].y, z: inks[0].z), inks[0].w)
        (placed.paper, placed.covering) = (.init(x: inks[1].x, y: inks[1].y, z: inks[1].z), inks[1].w)
        (placed.size, placed.coloring) = (size(over: frame), text == nil ? page.coloring : .glyph_coloring_code_text)
        (placed.side, placed.count) = (UInt32(sheet.side), UInt32(sheet.drawn?.count ?? 0))
        return placed
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (inks, sheet) = (colors.map { color in color.displayP3(in: frame.context) }, sheet(over: frame))
        let placed = placed(in: inks, setting: sheet, over: frame)
        let isRanked = placed.course.following == 0 && placed.shaping == 0 && placed.evenness == 1 && placed.jitter == 0 && placed.coloring != .glyph_coloring_code_per_cell
        return EffectDraw(
            placed, colors: inks, picture: sheet.drawn.map { drawn in .image(drawn.image) }, reach: frame.reach(of: placed.held.size, proportion: placed.held.aspect, turned: placed.follow > 0),
            refusal: isRanked ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (source, sheet) = try (textures.content(), sheet(over: frame))
        let working = frame.context.working(for: source)
        let glyphs = try textures.session.resources(of: Self.self, for: sheet, in: graph) { allocator throws(RenderingError) -> any MTLTexture in
            switch sheet.drawn {
            case let drawn?:
                let texture = try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try MTKTextureLoader(device: textures.session.device).newTexture(cgImage: drawn.image, options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
                }
                allocator.track(texture)
                return texture
            case nil: throw .unmet(.requiredInput)
            }
        }
        var placed = placed(in: colors.map { color in frame.context.straight(color, in: working) }, setting: sheet, over: frame)
        placed.luminance = .init(working.gamut.luminanceWeights)
        let set = placed.held
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in
            try guides.passes(Self.self, for: (input.pixelFormat, set.size, set.aspect), of: input, into: output, by: textures, in: frame, into: &graph) { step, led, shown, stream in
                var page = set
                page.course = guides.course(set.course, at: step)
                return page.plan(of: input, from: glyphs, led: led, into: shown, on: stream, step: stream.map { _ in step.index })
            }
        }
    }
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension imaging_mosaic_role: @retroactive CodingKeyRepresentable {}

extension GlyphMosaic.Glyphs: Codable {
    private enum CodingKeys: CodingKey { case text, font, shapes }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        let drawn = try stated.decodeIfPresent([String].self, forKey: .shapes)
        let shapes = drawn?.compactMap { text in Path(text) }
        switch shapes {
        case let shapes? where shapes.count == drawn?.count: self = .shapes(shapes)
        case .some: throw DecodingError.dataCorruptedError(forKey: .shapes, in: stated, debugDescription: "One of these shapes is no path. A path states the points of a step before its letter: 0 0 m 10 0 l h")
        case nil: self = .text(try stated.decode([String].self, forKey: .text), font: try stated.decodeIfPresent(String.self, forKey: .font))
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text, let font):
            try stated.encode(text, forKey: .text)
            try stated.encodeIfPresent(font, forKey: .font)
        case .shapes(let shapes): try stated.encode(shapes.map(\.description), forKey: .shapes)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GlyphMosaic.Glyphs { public static func characters(_ characters: String, font: String? = nil) -> Self { .text(characters.map { character in String(character) }, font: font) } }

extension EffectFrame {
    private var shortSide: Double { Double(max(context.pixelLength, min(bounds.width, bounds.height))) }

    fileprivate var pixelShare: Float { Float(Double(context.pixelLength) / shortSide) }

    internal func share(of length: EffectLength?) -> Float? { length.map { length in Float(points(length) / shortSide) } }

    fileprivate func reach(of height: Float, proportion: Float, turned: Bool = false) -> CGSize {
        let extent = SIMD2(Float(bounds.width), Float(bounds.height))
        let cells = (extent / (Float(shortSide) * height * SIMD2(proportion, 1))).rounded(.toNearestOrEven)
        let reach = extent / pointwiseMax(cells, .one) * (turned ? 1.5 : 1)
        return CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y))
    }
}

// --- [GLYPHS]

extension GlyphMosaic.Sheet {
    fileprivate func draw() -> Drawn? {
        let tiles = tiles.sorted { left, right in left.ink < right.ink }
        let columns = Int(Double(tiles.count).squareRoot().rounded(.up))
        let sheet = tiles.isEmpty ? nil : canvas(columns, (tiles.count + columns - 1) / columns)
        tiles.enumerated().forEach { index, tile in sheet?.draw(tile.image, in: CGRect(x: side * (index % columns), y: (sheet?.height ?? 0) - side * (index / columns + 1), width: side, height: side))
        }
        return sheet?.makeImage().map { image in Drawn(image: image, count: tiles.count) }
    }

    private var tiles: [(image: CGImage, ink: Int)] {
        let size = CGFloat(side)
        switch glyphs {
        case .text(let text, let name):
            let font = name.map { name in CTFont(name as CFString, size: 0.9 * size) } ?? CTFont(.userFixedPitch, size: 0.9 * size)
            return text.compactMap { text in
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
                return tile { canvas in
                    let bounds = CTLineGetImageBounds(line, canvas)
                    switch bounds.isEmpty {
                    case true: ()
                    case false:
                        let scale = min(1, size / max(bounds.width, bounds.height))
                        canvas.translateBy(x: size / 2, y: size / 2)
                        canvas.scaleBy(x: scale, y: scale)
                        canvas.translateBy(x: -bounds.midX, y: -bounds.midY)
                        CTLineDraw(line, canvas)
                    }
                }
            }
        case .shapes(let shapes):
            return shapes.compactMap { shape in
                tile { canvas in
                    canvas.translateBy(x: 0, y: size)
                    canvas.scaleBy(x: size, y: -size)
                    canvas.addPath(shape.cgPath)
                    canvas.fillPath()
                }
            }
        }
    }

    private func tile(_ draw: (CGContext) -> Void) -> (image: CGImage, ink: Int)? {
        canvas(1, 1).flatMap { canvas in
            draw(canvas)
            let ink = unsafe canvas.data.map { base in
                let bytes = unsafe base.assumingMemoryBound(to: UInt8.self)
                return (0..<side * side).reduce(0) { total, texel in total + Int(unsafe bytes[texel / side * canvas.bytesPerRow + 4 * (texel % side) + 3]) }
            }
            return canvas.makeImage().map { image in (image, ink ?? 0) }
        }
    }

    private func canvas(_ columns: Int, _ rows: Int) -> CGContext? {
        unsafe CGContext(
            data: nil, width: side * columns, height: side * rows, bitsPerComponent: UInt8.bitWidth, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big))
    }
}
