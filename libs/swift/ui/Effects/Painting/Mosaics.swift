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
public import Rendering
internal import ShadingLayout
public import SwiftUI
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Mosaic: RenderedEffect, LayerEffect, Simulated {
    public var work: imaging_mosaic = .regulatum
    public var block: EffectLength? = nil
    public var joint: EffectLength? = nil
    public var bevel: EffectLength? = nil
    public var grout: EffectColor? = nil
    public var laid: [imaging_mosaic_role: FieldPicture] = [:]
    public var guides: RowGuides = RowGuides()

    public var clock: SimulationClock { guides.clock }
    public var drivers: EffectDriver { guides.drivers.union(laid.values.drivers) }
    public var authoredColors: [EffectColor] { [joints] + guides.authoredColors + laid.values.authoredColors }

    private var joints: EffectColor { grout ?? .light(work.setting.grout, opacity: work.setting.covering) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let grout = joints.resolved(in: frame.context)
        let placed = placed(in: grout.displayP3, over: frame)
        let isGrid = placed.arrangement == .lattice && laid.isEmpty && placed.cuts.scatter == 0 && placed.cuts.wander == 0
        return EffectDraw(placed, palette: [grout], reach: frame.reach(of: placed.held.size, proportion: placed.held.proportion), refusal: isGrid ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let working = frame.context.working(for: source)
        let placed = placed(in: frame.context.straight(joints, in: working), over: frame).held
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_mosaic_role: any MTLTexture] {
            try graph.textures(of: laid, over: textures, in: frame) { role in
                switch role {
                case .detail: .map(atAnySize: true)
                case .edges: .map()
                case .drawing, .pieces: .integers
                case .glasses, .borders, .colors: .swatch(shading_color_pixel(space: working, alpha: .straight))
                default: .table
                }
            }
        }
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            let key = ComputeEffectSession.Identity(input.pixelFormat, placed.size, placed.proportion)
            return try guides.passes(Self.self, for: key, of: input, into: output, by: textures, in: frame, into: &graph, reading: read(in:_:)) {
                step, led, own, shown, stream throws(RenderingError) in
                var set = placed
                set.course = guides.course(work.course, at: step)
                return set.plan(of: input, led: led, reading: own ?? laid.mapValues { _ in input }, into: shown, on: stream, step: stream.map { _ in step.index })
            }
        }
    }

    private func placed(in grout: SIMD4<Float>, over frame: EffectFrame) -> imaging_mosaic {
        var placed = work
        placed.size = max(frame.share(of: block) ?? work.size, frame.pixelShare)
        (placed.setting.joint, placed.setting.bevel) = (frame.share(of: joint) ?? work.setting.joint, frame.share(of: bevel) ?? work.setting.bevel)
        (placed.setting.grout, placed.setting.covering) = (.init(x: grout.x, y: grout.y, z: grout.z), grout.w)
        return placed
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct GlyphMosaic: RenderedEffect, LayerEffect, Simulated {
    public enum Glyphs: Hashable, Sendable {
        case text([String], fonts: [String] = [], reading: [Int] = [])
        case shapes([Path])

        fileprivate var reading: [Int] {
            switch self {
            case .text(_, _, let letters): letters
            case .shapes: []
            }
        }

        fileprivate var characters: Int {
            switch self {
            case .text(let text, _, _): text.count
            case .shapes(let shapes): shapes.count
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
            let reading: RecordRows
        }

        private struct Tile {
            let image: CGImage
            let ink: Int
        }

        private static let widest = 1 << 14

        private static let known = Mutex(
            BoundedCache<Self, Drawn?>(capacity: 16, costLimit: 128 << 20) { _, drawn in (drawn.map { drawn in drawn.image.bytesPerRow * drawn.image.height } ?? 0, false) })

        let glyphs: Glyphs
        let side: Int
        let aspect: Float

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
    public var drivers: EffectDriver { guides.drivers.union(laid.values.drivers) }
    private var inks: [EffectColor] { [text ?? .light(page.text, opacity: page.inking), paper ?? .light(page.paper, opacity: page.covering)] }
    public var authoredColors: [EffectColor] { inks + guides.authoredColors + laid.values.authoredColors }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (inks, sheet) = (self.inks.map { color in color.resolved(in: frame.context) }, sheet(over: frame))
        let drawn = sheet.drawn
        var placed = placed(in: inks, space: .extendedLinearDisplayP3, side: sheet.side, count: drawn?.count ?? 0, weights: drawn?.weights ?? 0, over: frame)
        let pixels = frame.pixels
        placed.texels = imaging_glyph_grid(placed.held, UInt32(clamping: max(1, pixels.x)), UInt32(clamping: max(1, pixels.y)))
        let isGrid = laid.isEmpty && guides.pictures.isEmpty && placed.rows.finest <= 1 && placed.course.following == 0 && placed.course.contrast == 0
        let isRanked = isGrid && placed.shaping == 0 && (placed.evenness == 1 || placed.letters > 0) && placed.jitter == 0 && placed.coloring != .per_cell
        let canRead = placed.letters == 0 || !glyphs.reading.isEmpty
        let reach = frame.reach(cells: SIMD2(Float(placed.texels.x), Float(placed.texels.y)), turned: placed.follow > 0, angle: placed.course.hand + placed.rows.turn)
        return EffectDraw(
            placed, payload: drawn?.reading ?? RecordRows(), palette: inks, picture: drawn.map { drawn in .image(drawn.image) }, reach: reach,
            refusal: drawn == nil ? .unmet(.requiredInput) : isRanked && canRead ? nil : .textureInputs)
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let (source, sheet) = try (textures.content(), sheet(over: frame))
        let working = frame.context.working(for: source)
        let held = try textures.session.resources(of: Sheet.self, for: .init(sheet), in: graph) {
            allocator throws(RenderingError) -> (characters: any MTLTexture, text: [imaging_glyph_role: any MTLTexture], count: Int, weights: Int) in
            let drawn = try RenderingError.require(sheet.drawn, or: .unmet(.requiredInput))
            let characters = try FieldPicture.image(drawn.image).texture(on: allocator.device)
            let letters = sheet.glyphs.reading.map { letter in SIMD4<Float>(Float(letter), 0, 0, 0) }
            let text: [imaging_glyph_role: any MTLTexture] = try letters.isEmpty ? [:] : [.text: ImageColorTable(letters, on: allocator.device).texture]
            allocator.track(characters)
            text.values.forEach { text in allocator.track(text) }
            return (characters: characters, text: text, count: drawn.count, weights: drawn.weights)
        }
        var placed = placed(in: inks.map { color in color.resolved(in: frame.context) }, space: working, side: sheet.side, count: held.count, weights: held.weights, over: frame)
        placed.luminance = .init(working.gamut.luminanceWeights)
        let set = placed.held
        func read(in frame: EffectFrame, _ graph: inout PassGraph) throws(RenderingError) -> [imaging_glyph_role: any MTLTexture] {
            try graph.textures(of: laid, over: textures, in: frame) { role in
                switch role {
                case .detail: .map(atAnySize: true)
                case .inks: .swatch(shading_color_pixel(space: working, alpha: .straight))
                default: .table
                }
            }.merging(held.text) { _, text in text }
        }
        try textures.filter(in: frame, into: &graph) { input, output, graph throws(RenderingError) in
            let key = ComputeEffectSession.Identity(input.pixelFormat, set.size, set.aspect)
            let standing = laid.mapValues { _ in input }.merging(held.text) { _, text in text }
            return try guides.passes(Self.self, for: key, of: input, into: output, by: textures, in: frame, into: &graph, reading: read(in:_:)) {
                step, led, own, shown, stream throws(RenderingError) in
                var page = set
                page.course = guides.course(set.course, at: step)
                return page.plan(of: input, from: held.characters, led: led, reading: own ?? standing, into: shown, on: stream, step: stream.map { _ in step.index })
            }
        }
    }

    private func size(over frame: EffectFrame) -> Float { max(frame.share(of: cell) ?? page.size, frame.pixelShare) }

    private func sheet(over frame: EffectFrame) -> Sheet {
        let aspect = page.held.aspect
        let pixels = size(over: frame) * max(1, aspect) / frame.pixelShare
        let level = pixels.isNormal && pixels > 0 ? min(max(log2(pixels).rounded(.up), 5), 8) : 5
        return Sheet(glyphs: glyphs, side: 1 << Int(level), aspect: aspect)
    }

    private func placed(in inks: [EffectContext.ResolvedColor], space: PixelColorSpace, side: Int, count: Int, weights: Int, over frame: EffectFrame) -> imaging_glyph_page {
        var placed = page
        let (textInk, paperInk) = (inks[0].straight(in: space), inks[1].straight(in: space))
        (placed.text, placed.inking) = (.init(x: textInk.x, y: textInk.y, z: textInk.z), textInk.w)
        (placed.paper, placed.covering) = (.init(x: paperInk.x, y: paperInk.y, z: paperInk.z), paperInk.w)
        (placed.size, placed.coloring) = (size(over: frame), text == nil ? page.coloring : .text)
        (placed.side, placed.count, placed.weights) = (UInt32(side), UInt32(count), UInt32(weights))
        placed.letters = glyphs.reading.isEmpty ? page.letters : UInt32(glyphs.reading.count)
        return placed
    }
}

extension GlyphMosaic.Glyphs: Codable {
    private enum CodingKeys: CodingKey { case text, fonts, reading, shapes }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        let drawn = try stated.decodeIfPresent([String].self, forKey: .shapes)
        let shapes = drawn?.compactMap { text in Path(text) }
        switch shapes {
        case let shapes? where shapes.count == drawn?.count: self = .shapes(shapes)
        case .some:
            throw DecodingError.dataCorruptedError(
                forKey: .shapes, in: stated, debugDescription: "One of these shapes is no path. A path states the points of a step before its letter: 0 0 m 10 0 l h")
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

extension GlyphMosaic.Glyphs {
    public static func characters(_ characters: String, font: String? = nil) -> Self { .text(characters.map { character in String(character) }, fonts: [font].compactMap(\.self)) }

    public static func words(_ words: String, fonts: [String]) -> Self {
        let letters = words.map { letter in letter.isNewline ? " " : String(letter) }
        let characters = Set(letters).sorted()
        let places = Dictionary(uniqueKeysWithValues: zip(characters, characters.indices))
        return .text(characters, fonts: fonts, reading: letters.compactMap { letter in places[letter] })
    }
}

extension GlyphMosaic.Sheet {
    private var faces: [CTFont] {
        let size = CGFloat(side)
        return switch glyphs {
        case .text(_, let fonts, _) where fonts.isEmpty: [CTFont(.userFixedPitch, size: 0.9 * size)]
        case .text(_, let fonts, _): fonts.map { name in CTFont(name as CFString, size: (glyphs.reading.isEmpty ? 0.9 : 0.75) * size) }
        case .shapes: []
        }
    }

    fileprivate func draw() -> Drawn? {
        let (faces, reading, room) = (faces, glyphs.reading, Self.widest / side)
        let (count, overflows) = glyphs.characters.multipliedReportingOverflow(by: max(faces.count, 1))
        let made = !overflows && count <= room * room && reading.allSatisfy((0..<glyphs.characters).contains) ? tiles(in: faces) : []
        let (shown, weights) = (made.compactMap(\.self), reading.isEmpty ? 1 : faces.count)
        let tiles = reading.isEmpty ? shown.sorted { left, right in left.ink < right.ink } : shown.count == made.count ? shown : []
        let columns = Int(Double(tiles.count).squareRoot().rounded(.up))
        let sheet = tiles.isEmpty ? nil : canvas(columns, (tiles.count + columns - 1) / columns)
        let height = sheet?.height ?? 0
        tiles.enumerated().forEach { index, tile in
            let (across, up) = (side * (index % columns), height - side * (index / columns + 1))
            sheet?.draw(tile.image, in: CGRect(x: across, y: up, width: side, height: side))
        }
        let inks = tiles.map { tile in UInt32(tile.ink) }
        let rows = reading.isEmpty ? RecordRows() : RecordRows(reading.map(UInt32.init) + inks + inks.sorted())
        return sheet?.makeImage().map { image in Drawn(image: image, count: tiles.count, weights: weights, reading: rows) }
    }

    private func tiles(in faces: [CTFont]) -> [Tile?] {
        let size = CGFloat(side)
        switch glyphs {
        case .text(let text, _, let letters):
            return product(faces, text).map { font, text in
                let line = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
                return tile { canvas in
                    let inked = CTLineGetImageBounds(line, canvas)
                    let bounds = inked.isNull ? .zero : inked
                    let scale = min(1, size / max(bounds.width, bounds.height, 1))
                    let middle = letters.isEmpty ? bounds.midY : (CTFontGetAscent(font) - CTFontGetDescent(font)) / 2
                    canvas.translateBy(x: size / 2, y: size / 2)
                    canvas.scaleBy(x: scale, y: scale)
                    canvas.translateBy(x: -bounds.midX, y: -middle)
                    CTLineDraw(line, canvas)
                }
            }
        case .shapes(let shapes):
            return shapes.map { shape in
                tile { canvas in
                    canvas.translateBy(x: 0, y: size)
                    canvas.scaleBy(x: size, y: -size)
                    canvas.addPath(shape.cgPath)
                    canvas.fillPath()
                }
            }
        }
    }

    private func tile(_ draw: (CGContext) -> Void) -> Tile? {
        canvas(1, 1).flatMap { canvas in
            draw(canvas)
            let ink: Int? = unsafe canvas.data.map { base in
                let bytes = unsafe base.assumingMemoryBound(to: UInt8.self)
                let visible = Float(side) * SIMD2(aspect, 1) / max(aspect, 1)
                let inset = (SIMD2(repeating: Float(side)) - visible) / 2
                let ink = (0..<side * side).reduce(Float.zero) { total, texel in
                    let (row, column) = texel.quotientAndRemainder(dividingBy: side)
                    let start = SIMD2(Float(column), Float(row))
                    let span = pointwiseMax(.zero, pointwiseMin(start + .one, inset + visible) - pointwiseMax(start, inset))
                    return total + span.x * span.y * Float(unsafe bytes[row * canvas.bytesPerRow + 4 * column + 3])
                }
                return Int(ink.rounded())
            }
            return canvas.makeImage().map { image in Tile(image: image, ink: ink ?? 0) }
        }
    }

    private func canvas(_ columns: Int, _ rows: Int) -> CGContext? {
        unsafe CGContext(
            data: nil, width: side * columns, height: side * rows, bitsPerComponent: UInt8.bitWidth, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EffectFrame {
    fileprivate var pixelShare: Float { Float(Double(pixelSize.width) / shortSide) }

    fileprivate func reach(of height: Float, proportion: Float) -> CGSize {
        let extent = SIMD2(Float(bounds.width), Float(bounds.height))
        let cells = (extent / (Float(shortSide) * height * SIMD2(proportion, 1))).rounded(.toNearestOrEven)
        return reach(cells: pointwiseMax(cells, .one), turned: false, angle: 0)
    }

    fileprivate func reach(cells: SIMD2<Float>, turned: Bool, angle: Float) -> CGSize {
        func projected(_ extent: SIMD2<Float>) -> SIMD2<Float> { abs(cos(angle)) * extent + abs(sin(angle)) * SIMD2(extent.y, extent.x) }
        let pitch = projected(SIMD2(Float(bounds.width), Float(bounds.height))) / cells
        let reach = projected(pitch * (turned ? 1.5 : 1))
        return CGSize(width: CGFloat(reach.x), height: CGFloat(reach.y))
    }
}
