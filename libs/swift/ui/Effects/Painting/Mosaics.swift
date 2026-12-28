internal import Algorithms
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
        let laid = try graph.textures(laying: self.laid, numbers: [.drawing, .pieces], tones: [.detail, .distances, .edges], colors: [.glasses, .borders, .colors], in: working, over: textures, in: frame)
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
        case text([String], fonts: [String] = [], reading: [Int] = [])
        case shapes([Path])

        fileprivate var reading: [Int] {
            switch self {
            case .text(_, _, let letters): letters
            case .shapes: []
            }
        }

        public func hash(into hasher: inout Hasher) {
            switch self {
            case .text(let text, let fonts, let letters):
                hasher.combine(text)
                hasher.combine(fonts)
                hasher.combine(letters)
            case .shapes(let shapes): hasher.combine(shapes.count)
            }
        }
    }

    fileprivate struct Sheet: Hashable, Sendable {
        struct Drawn: Sendable {
            let image: CGImage
            let count: Int
            let weights: Int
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
    public var laid: [imaging_glyph_role: FieldPicture] = [:]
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
        (placed.side, placed.count, placed.weights) = (UInt32(sheet.side), UInt32(sheet.drawn?.count ?? 0), UInt32(sheet.drawn?.weights ?? 0))
        placed.letters = glyphs.reading.isEmpty ? page.letters : UInt32(glyphs.reading.count)
        return placed
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (inks, sheet) = (colors.map { color in color.displayP3(in: frame.context) }, sheet(over: frame))
        let placed = placed(in: inks, setting: sheet, over: frame)
        let isGrid = laid.isEmpty && placed.letters == 0 && placed.rows.finest <= 1 && [placed.course.following, placed.rows.turn, placed.rows.stagger].allSatisfy { share in share == 0 }
        let isRanked = isGrid && placed.shaping == 0 && placed.evenness == 1 && placed.jitter == 0 && placed.coloring != .glyph_coloring_code_per_cell
        return EffectDraw(
            placed, colors: inks, picture: sheet.drawn.map { drawn in .image(drawn.image) }, reach: frame.reach(of: placed.held.size, proportion: placed.held.aspect, turned: placed.follow > 0),
            refusal: isRanked ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (source, sheet) = try (textures.content(), sheet(over: frame))
        let working = frame.context.working(for: source)
        let (characters, text) = try textures.session.resources(of: Self.self, for: sheet, in: graph) { allocator throws(RenderingError) -> (any MTLTexture, (any MTLTexture)?) in
            switch sheet.drawn {
            case let drawn?:
                let texture = try RenderingError.bridging(as: RenderingError.renderFailed) {
                    try MTKTextureLoader(device: textures.session.device).newTexture(cgImage: drawn.image, options: [.SRGB: false, .textureUsage: MTLTextureUsage.shaderRead.rawValue])
                }
                let text = try glyphs.reading.isEmpty ? nil : ImageGPU.table(glyphs.reading.map { letter in SIMD4(Float(letter), 0, 0, 0) }, on: allocator.device)
                allocator.track(texture)
                text.map { text in allocator.track(text) }
                return (texture, text)
            case nil: throw .unmet(.requiredInput)
            }
        }
        var placed = placed(in: colors.map { color in frame.context.straight(color, in: working) }, setting: sheet, over: frame)
        placed.luminance = .init(working.gamut.luminanceWeights)
        let set = placed.held
        let held = try graph.textures(laying: self.laid, tones: [.detail], colors: [.inks], in: working, over: textures, in: frame)
        let laid = text.map { text in held.merging([.text: text]) { _, text in text } } ?? held
        try EffectLibrary.filter(Self.self, source: source, destination: textures.destination, context: frame.context, session: textures.session, into: &graph) {
            input, output, graph throws(RenderingError) in
            try guides.passes(Self.self, for: (input.pixelFormat, set.size, set.aspect), of: input, into: output, by: textures, in: frame, into: &graph) { step, led, shown, stream in
                var page = set
                page.course = guides.course(set.course, at: step)
                return page.plan(of: input, from: characters, led: led, reading: laid, into: shown, on: stream, step: stream.map { _ in step.index })
            }
        }
    }
}

// --- [DOCUMENTS] -----------------------------------------------------------------------

extension imaging_mosaic_role: @retroactive CodingKeyRepresentable {}

extension imaging_glyph_role: @retroactive CodingKeyRepresentable {}

extension GlyphMosaic.Glyphs: Codable {
    private enum CodingKeys: CodingKey { case text, fonts, reading, shapes }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        let drawn = try stated.decodeIfPresent([String].self, forKey: .shapes)
        let shapes = drawn?.compactMap { text in Path(text) }
        switch shapes {
        case let shapes? where shapes.count == drawn?.count: self = .shapes(shapes)
        case .some: throw DecodingError.dataCorruptedError(forKey: .shapes, in: stated, debugDescription: "One of these shapes is no path. A path states the points of a step before its letter: 0 0 m 10 0 l h")
        case nil:
            self = .text(
                try stated.decode([String].self, forKey: .text), fonts: try stated.decodeIfPresent([String].self, forKey: .fonts) ?? [],
                reading: try stated.decodeIfPresent([Int].self, forKey: .reading) ?? [])
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var stated = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .text(let text, let fonts, let letters):
            try stated.encode(text, forKey: .text)
            try stated.encode(fonts, forKey: .fonts)
            try stated.encode(letters, forKey: .reading)
        case .shapes(let shapes): try stated.encode(shapes.map(\.description), forKey: .shapes)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GlyphMosaic.Glyphs {
    public static func characters(_ characters: String, font: String? = nil) -> Self { .text(characters.map { character in String(character) }, fonts: [font].compactMap(\.self)) }

    public static func words(_ words: String, fonts: [String]) -> Self {
        let letters = words.map { letter in letter.isNewline ? " " : String(letter) }
        let characters = Set(letters).sorted()
        let places = Dictionary(uniqueKeysWithValues: zip(characters, characters.indices))
        return .text(characters, fonts: fonts, reading: letters.compactMap { letter in places[letter] })
    }
}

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

extension PassGraph {
    fileprivate mutating func textures<Role: Hashable>(
        laying pictures: [Role: FieldPicture], numbers: Set<Role> = [], tones: Set<Role>, colors: Set<Role>, in working: PixelColorSpace, over textures: EffectTextures, in frame: EffectFrame
    ) throws(RenderingError) -> [Role: any MTLTexture] {
        let held = try pictures.map { role, picture throws(RenderingError) -> (Role, (any MTLTexture)?) in
            let data = picture.holding(.data)
            return switch (tones.contains(role), numbers.contains(role), colors.contains(role)) {
            case (true, _, _): (role, try texture(laying: data, over: textures, in: frame))
            case (_, true, _): (role, try texture(laying: data, sampling: .nearest, over: textures, in: frame))
            case (_, _, true): (role, try texture(of: picture, as: metal_pixel_encoding(space: working, alpha: .straight), over: textures, in: frame))
            case (false, false, false): (role, try texture(of: data, over: textures, in: frame))
            }
        }
        return Dictionary(uniqueKeysWithValues: held).compactMapValues(\.self)
    }
}

// --- [GLYPHS]

extension GlyphMosaic.Sheet {
    fileprivate func draw() -> Drawn? {
        let (tiles, weights) = glyphs.reading.isEmpty ? (tiles.sorted { left, right in left.ink < right.ink }, 1) : (tiles, faces.count)
        let columns = Int(Double(tiles.count).squareRoot().rounded(.up))
        let sheet = tiles.isEmpty ? nil : canvas(columns, (tiles.count + columns - 1) / columns)
        tiles.enumerated().forEach { index, tile in sheet?.draw(tile.image, in: CGRect(x: side * (index % columns), y: (sheet?.height ?? 0) - side * (index / columns + 1), width: side, height: side))
        }
        return sheet?.makeImage().map { image in Drawn(image: image, count: tiles.count, weights: weights) }
    }

    private var faces: [CTFont] {
        let size = CGFloat(side)
        return switch glyphs {
        case .text(_, let fonts, _) where fonts.isEmpty: [CTFont(.userFixedPitch, size: 0.9 * size)]
        case .text(_, let fonts, _): fonts.map { name in CTFont(name as CFString, size: (glyphs.reading.isEmpty ? 0.9 : 0.75) * size) }
        case .shapes: []
        }
    }

    private var tiles: [(image: CGImage, ink: Int)] {
        let size = CGFloat(side)
        switch glyphs {
        case .text(let text, _, let letters):
            return product(faces, text).compactMap { font, text in
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
                return tile { canvas in
                    let bounds = CTLineGetImageBounds(line, canvas)
                    switch bounds.isEmpty {
                    case true: ()
                    case false:
                        let scale = min(1, size / max(bounds.width, bounds.height))
                        let middle = letters.isEmpty ? bounds.midY : (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
                        canvas.translateBy(x: size / 2, y: size / 2)
                        canvas.scaleBy(x: scale, y: scale)
                        canvas.translateBy(x: -bounds.midX, y: -middle)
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
