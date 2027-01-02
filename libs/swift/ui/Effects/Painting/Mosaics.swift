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
        let isGrid = placed.arrangement == .lattice && laid.isEmpty && guides.pictures.isEmpty && placed.cuts.scatter == 0 && placed.cuts.wander == 0
        let held = placed.held
        return EffectDraw(placed, palette: [grout], reach: frame.reach(of: held.size, proportion: held.proportion), refusal: isGrid ? nil : .textureInputs)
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
                let set = placed.with { set in set.course = guides.course(work.course, at: step) }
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

        fileprivate var layout: (characters: Int, faces: Int, reading: [Int]) {
            switch self {
            case .text(let text, let fonts, let reading): (text.count, max(1, fonts.count), reading)
            case .shapes(let shapes): (shapes.count, 1, [])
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

    struct Sheet: Hashable, Sendable {
        struct Drawn: Sendable {
            let image: CGImage
            let reading: RecordRows
        }

        let glyphs: Glyphs
        let columns: Int
        let side: Int
        let aspect: Float

        func drawn(in frame: EffectFrame) throws(RenderingError) -> Drawn { try frame.budget.caches.sheets.value(forKey: self, orInsert: draw) }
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
        do throws(RenderingError) {
            let sheet = try sheet(over: frame)
            let drawn = try sheet.drawn(in: frame)
            let inks = self.inks.map { color in color.resolved(in: frame.context) }
            var placed = placed(in: inks, space: .extendedLinearDisplayP3, side: sheet.side, over: frame)
            let pixels = frame.pixels
            placed.texels = imaging_glyph_grid(placed.held, UInt32(clamping: max(1, pixels.x)), UInt32(clamping: max(1, pixels.y)))
            let isGrid = laid.isEmpty && guides.pictures.isEmpty && placed.rows.finest <= 1 && placed.course.following == 0 && placed.course.contrast == 0
            let isRanked = isGrid && placed.shaping == 0 && (placed.evenness == 1 || placed.letters > 0) && placed.jitter == 0 && placed.coloring != .per_cell
            let canRead = placed.letters == 0 || !drawn.reading.bytes.isEmpty
            let reach = frame.reach(cells: SIMD2(Float(placed.texels.x), Float(placed.texels.y)), turned: placed.follow > 0, angle: placed.course.hand + placed.rows.turn)
            return EffectDraw(placed, payload: drawn.reading, palette: inks, picture: .image(drawn.image), reach: reach, refusal: isRanked && canRead ? nil : .textureInputs)
        } catch { return EffectDraw.unchanged.refused(by: error) }
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let sheet = try sheet(over: frame, limit: source.device.maximumTexture2DExtent)
        let working = frame.context.working(for: source)
        let held = try textures.session.resources(of: Sheet.self, for: .init(sheet), in: graph) {
            allocator throws(RenderingError) -> (characters: any MTLTexture, text: [imaging_glyph_role: any MTLTexture]) in
            let drawn = try sheet.drawn(in: frame)
            let characters = try FieldPicture.image(drawn.image).texture(on: allocator.device)
            let letters = glyphs.layout.reading.map { letter in SIMD4<Float>(Float(letter), 0, 0, 0) }
            let text: [imaging_glyph_role: any MTLTexture] = try letters.isEmpty ? [:] : [.text: ImageColorTable(letters, on: allocator.device).texture]
            let allocations: [any MTLAllocation] = [characters, text[.text]].compactMap(\.self)
            allocator.track(allocations)
            return (characters, text)
        }
        let set = placed(in: inks.map { color in color.resolved(in: frame.context) }, space: working, side: sheet.side, over: frame).held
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
            return try guides.passes(Self.self, for: key, of: input, into: output, by: textures, in: frame, into: &graph, reading: read(in:_:)) {
                step, led, own, shown, stream throws(RenderingError) in
                let page = set.with { page in page.course = guides.course(set.course, at: step) }
                let reading = own ?? laid.mapValues { _ in input }.merging(held.text) { _, text in text }
                return page.plan(of: input, from: held.characters, led: led, reading: reading, into: shown, on: stream, step: stream.map { _ in step.index })
            }
        }
    }

    private func size(over frame: EffectFrame) -> Float { max(frame.share(of: cell) ?? page.size, frame.pixelShare) }

    private func sheet(over frame: EffectFrame, limit: Int = Int(shading_grid_common_side)) throws(RenderingError) -> Sheet {
        let (characters, faces, reading) = glyphs.layout
        try RenderingError.require(characters > 0 && faces <= limit / characters && reading.count <= limit * limit, .requiredInput)
        let columns = Int(Double(characters * faces).squareRoot().rounded(.up))
        let aspect = page.held.aspect
        let pixels = size(over: frame) * max(1, aspect) / frame.pixelShare
        let level = log2(min(max(Float(page.held.areas), pixels), Float(imaging_glyph_side))).rounded(.up)
        return Sheet(glyphs: glyphs, columns: columns, side: min(1 << Int(level), limit / columns), aspect: aspect)
    }

    private func placed(in inks: [EffectContext.ResolvedColor], space: PixelColorSpace, side: Int, over frame: EffectFrame) -> imaging_glyph_page {
        var placed = page
        let (characters, faces, reading) = glyphs.layout
        let (textInk, paperInk) = (inks[0].straight(in: space), inks[1].straight(in: space))
        (placed.text, placed.inking) = (.init(x: textInk.x, y: textInk.y, z: textInk.z), textInk.w)
        (placed.paper, placed.covering) = (.init(x: paperInk.x, y: paperInk.y, z: paperInk.z), paperInk.w)
        (placed.size, placed.coloring) = (size(over: frame), text == nil ? page.coloring : .text)
        (placed.side, placed.count, placed.weights) = (UInt32(side), UInt32(characters * faces), reading.isEmpty ? 1 : UInt32(faces))
        placed.letters = reading.isEmpty ? page.letters : UInt32(reading.count)
        placed.luminance = .init(space.gamut.luminanceWeights)
        return placed
    }
}

extension GlyphMosaic.Glyphs: Codable {
    private enum CodingKeys: CodingKey { case text, fonts, reading, shapes }

    public init(from decoder: any Decoder) throws(any Error) {
        let stated = try decoder.container(keyedBy: CodingKeys.self)
        switch try stated.decodeIfPresent([String].self, forKey: .shapes) {
        case let shapes?:
            self = .shapes(
                try shapes.map { text in
                    try DecodingError.require(
                        Path(text),
                        or: .dataCorruptedError(forKey: .shapes, in: stated, debugDescription: "One of these shapes is no path. A path states the points of a step before its letter: 0 0 m 10 0 l h"))
                })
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
        return .text(characters, fonts: fonts, reading: letters.map { letter in characters.partitioningIndex { character in character >= letter } })
    }
}

extension GlyphMosaic.Sheet {
    private func draw() throws(RenderingError) -> Drawn {
        let (characters, faces, reading) = glyphs.layout
        try RenderingError.require(reading.allSatisfy((0..<characters).contains), .requiredInput)
        let height = side * ((characters * faces + columns - 1) / columns)
        let space = try RenderingError.require(PixelColorSpace.sRGB.cgColorSpace, or: .unavailable(.colorSpace(CGColorSpace.sRGB as String)))
        let canvas = try BitmapLayout.rgba8.context(width: columns * side, height: height, in: space)
        canvas.clear(CGRect(x: 0, y: 0, width: canvas.width, height: height))
        let size = CGFloat(side)
        func cell(_ index: Int) -> CGRect { CGRect(x: side * (index % columns), y: side * (index / columns), width: side, height: side) }
        func destination(_ index: Int) -> CGRect {
            let source = cell(index)
            return CGRect(x: source.minX, y: CGFloat(height) - source.maxY, width: size, height: size)
        }
        let visible = Double(side) * SIMD2(Double(aspect), 1) / max(Double(aspect), 1)
        func weights(_ length: Double) -> [(offset: Int, share: Double)] {
            let inset = (Double(side) - length) / 2
            return (0..<side).compactMap { index in
                let share = min(Double(index + 1), inset + length) - max(Double(index), inset)
                return share > 0 ? (index, share) : nil
            }
        }
        let (across, down) = (weights(visible.x), weights(visible.y))
        func tile(_ index: Int, _ draw: () -> Void) throws(RenderingError) -> UInt32 {
            let area = destination(index)
            canvas.saveGState()
            canvas.clip(to: area)
            canvas.translateBy(x: area.minX, y: area.minY)
            canvas.textMatrix = .identity
            canvas.textPosition = .zero
            draw()
            canvas.restoreGState()
            let ink = try canvas.withBitmapBytes { bytes, stride in
                let start = Int(cell(index).minY) * stride + Int(area.minX) * MemoryLayout<SIMD4<UInt8>>.stride
                return down.reduce(0.0) { sum, row in
                    let line = start + row.offset * stride
                    return sum + row.share
                        * across.reduce(0.0) { total, column in
                            let pixel = bytes.load(fromByteOffset: line + column.offset * MemoryLayout<SIMD4<UInt8>>.stride, as: SIMD4<UInt8>.self)
                            return total + column.share * Double(pixel.w)
                        }
                }
            }
            return UInt32(ink.rounded())
        }
        let inks: [UInt32] =
            switch glyphs {
            case .text(let text, let fonts, _):
                try product(fonts.isEmpty ? [CTFont(.userFixedPitch, size: size)] : fonts.map { name in CTFont(name as CFString, size: size) }, text).enumerated().map {
                    index, pair throws(RenderingError) in
                    let (font, letter) = pair
                    let line = CTLineCreateWithAttributedString(NSAttributedString(string: letter, attributes: [NSAttributedString.Key(kCTFontAttributeName as String): font]))
                    let runs = try RenderingError.require(CTLineGetGlyphRuns(line) as? [CTRun], or: .unmet(.requiredInput))
                    let complete = runs.allSatisfy { run in
                        var glyphs = [CGGlyph](repeating: 0, count: CTRunGetGlyphCount(run))
                        unsafe CTRunGetGlyphs(run, CFRange(), &glyphs)
                        return !glyphs.contains(0)
                    }
                    let inked = CTLineGetImageBounds(line, nil)
                    try RenderingError.require(complete && CTLineGetGlyphCount(line) > 0 && (!inked.isNull || letter.allSatisfy(\.isWhitespace)), .requiredInput)
                    let bounds = inked.isNull ? .zero : inked
                    let (ascent, descent) = (CTFontGetAscent(font), CTFontGetDescent(font))
                    let middle = reading.isEmpty ? bounds.midY : (ascent - descent) / 2
                    let scale = size / max(ascent + descent + CTFontGetLeading(font), bounds.width, bounds.height + 2 * abs(bounds.midY - middle), size)
                    return try tile(index) {
                        canvas.translateBy(x: size / 2, y: size / 2)
                        canvas.scaleBy(x: scale, y: scale)
                        canvas.translateBy(x: -bounds.midX, y: -middle)
                        CTLineDraw(line, canvas)
                    }
                }
            case .shapes(let shapes):
                try shapes.indexed().map { index, shape throws(RenderingError) in
                    try tile(index) {
                        canvas.translateBy(x: 0, y: size)
                        canvas.scaleBy(x: size, y: -size)
                        canvas.addPath(shape.cgPath)
                        canvas.fillPath()
                    }
                }
            }
        let image = try RenderingError.require(canvas.makeImage(), or: .renderFailed(nil))
        let ranks = reading.isEmpty ? inks.indices.sorted { left, right in inks[left] < inks[right] } : []
        let moves = ranks.lazy.indexed().filter { index, source in index != source }
        canvas.setBlendMode(.copy)
        let placed = moves.allSatisfy { index, source in image.cropping(to: cell(source)).map { glyph in canvas.draw(glyph, in: destination(index), by: .none, options: nil) } == true }
        try RenderingError.require(placed, .renderFailed(nil))
        let sheet = try moves.isEmpty ? image : RenderingError.require(canvas.makeImage(), or: .renderFailed(nil))
        let rows = reading.isEmpty ? RecordRows() : RecordRows(reading.map(UInt32.init) + inks + inks.sorted())
        return Drawn(image: sheet, reading: rows)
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
