internal import Algorithms
public import CoreGraphics
public import CoreText
internal import Encoding
internal import Foundation
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import ParametersLayout
public import Rendering
internal import VectorLayout
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlyphField: Sendable {
    @MemberwiseInit(.public) public struct Appearance: Equatable, Sendable {
        public var shown: Float = 1
        public var shift: SIMD2<Float> = .zero
        public var blur: SIMD2<Float> = .zero
        public var grain: Float = 0
        public var softness: Float = 0
    }

    fileprivate final class Tables: Sendable {
        let outlines: any MTLBuffer
        let pictures: any MTLBuffer
        let texels: any MTLBuffer

        init(outlines: any MTLBuffer, pictures: any MTLBuffer, texels: any MTLBuffer) { (self.outlines, self.pictures, self.texels) = (outlines, pictures, texels) }
    }

    public struct Letter: Sendable {
        public var transform: simd_float4x4
        public var color: SIMD4<Float>
        public var appearance = Appearance()
        public let rank: Int?

        fileprivate let tables: Tables
        fileprivate let outline: UInt32
        fileprivate let picture: UInt32
    }

    struct Bitmap: Sendable {
        let bounds: SIMD4<Float>
        let size: SIMD2<UInt32>
        let pixels: [SIMD4<Float16>]
    }

    enum Shape: Sendable {
        case outline(GlyphOutline)
        case bitmap(Bitmap)

        var outline: GlyphOutline? { if case .outline(let outline) = self { outline } else { nil } }
        var bitmap: Bitmap? { if case .bitmap(let bitmap) = self { bitmap } else { nil } }
    }

    struct Shaped: Sendable {
        let shape: Shape
        let transform: simd_float4x4
        let rank: Int?
    }

    public var letters: [Letter]
}

// --- [DRAWING]

extension GlyphField {
    public init(_ glyphs: [(outline: GlyphOutline, clipTransform: simd_float4x4)], color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) {
        try self.init(glyphs.enumerated().map { rank, glyph in Shaped(shape: .outline(glyph.outline), transform: glyph.clipTransform, rank: rank) }, color: color, on: device)
    }

    public init(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil, on device: any MTLDevice
    ) throws(RenderingError) {
        let limit = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float16>>.stride)
        try self.init(Self.shaped(in: lines, source: source, color: color, rasterScale: rasterScale, rasterColorSpace: rasterColorSpace, texelLimit: limit), color: color, on: device)
    }

    private init(_ shaped: [Shaped], color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) {
        let drawn = shaped.filter { glyph in glyph.shape.outline?.path.verbs.isEmpty != true }
        switch drawn.first {
        case nil:
            letters = []
            return
        case .some: break
        }
        _ = try UInt32(rows: drawn.count)
        let shapes = Array(drawn.lazy.compactMap(\.shape.outline).uniqued())
        let bitmaps = drawn.compactMap(\.shape.bitmap)
        let offsets = bitmaps.lazy.map(\.pixels.count).offsets
        let count = offsets.last ?? 0
        _ = try UInt32(rows: count)
        let pixels = try bitmaps.isEmpty ? nil : device.buffer(of: SIMD4<Float16>.self, count: count, options: .storageModeShared, label: "GlyphTexels")
        let outlines = try shapes.isEmpty ? RenderingError.require(pixels, or: .unavailable(.plan)) : Self.written(shapes, on: device)
        let texels = pixels ?? outlines
        let framed = zip(bitmaps, offsets).map { bitmap, first in
            bitmap.pixels.withUnsafeBytes { source in
                let start = unsafe texels.contents().advanced(by: first * MemoryLayout<SIMD4<Float16>>.stride)
                unsafe UnsafeMutableRawBufferPointer(start: start, count: source.count).copyMemory(from: source)
            }
            return vector_glyph_picture(bounds: bitmap.bounds, width: bitmap.size.x, height: bitmap.size.y, first_texel: UInt32(first))
        }
        let tables = Tables(outlines: outlines, pictures: try framed.isEmpty ? outlines : device.buffer(copying: framed.span, label: "GlyphPictures"), texels: texels)
        let places = Dictionary(uniqueKeysWithValues: zip(shapes, UInt32.zero...))
        let pictures = drawn.lazy.reductions(UInt32.zero) { count, glyph in glyph.shape.bitmap == nil ? count : count + 1 }
        let absent = UInt32(vector_shape.absent_index)
        letters = try zip(drawn, pictures).map { glyph, picture throws(RenderingError) in
            let indices: (outline: UInt32, picture: UInt32) =
                switch glyph.shape {
                case .outline(let shape): (try RenderingError.require(places[shape], or: .unavailable(.plan)), absent)
                case .bitmap: (absent, picture)
                }
            return Letter(transform: glyph.transform, color: color, rank: glyph.rank, tables: tables, outline: indices.outline, picture: indices.picture)
        }
    }

    public func pass(into target: any MTLTexture, embolden: Float = 0, load: MTLLoadAction = .load) -> Pass {
        let runs = letters.filter { letter in letter.appearance.shown > 0 }.chunked { one, other in one.tables === other.tables }
        let limit = min(Int(UInt32.max), target.device.maxBufferLength / MemoryLayout<vector_glyph>.stride)
        return .render(into: target, load: load, label: "Glyphs") {
            runs.flatMap { run in run.chunks(ofCount: limit) }.map { run -> Pass.RenderCommand in
                let tables = run[run.startIndex].tables
                let glyphs = run.map { letter in letter.glyph(embolden: embolden) }
                return .draw(
                    .functions(vertex: "vector_glyph_vertex", fragment: "vector_glyph_fragment", library: .bundle(VectorScene.shaders), blendModes: [.premultipliedAlpha]),
                    .primitives(.triangleStrip, vertexCount: 4, instances: glyphs.count), vertexBindings: [.buffer(3): .value(SIMD2(Float(target.width), Float(target.height)))],
                    fragmentBindings: [.buffer(3): .buffer(tables.texels)], sharedBindings: [.buffer(0): .array(glyphs), .buffer(1): .buffer(tables.outlines), .buffer(2): .buffer(tables.pictures)])
            }
        }
    }

    private static func written(_ outlines: [GlyphOutline], on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try RecordArena.with { arena throws(RenderingError) in
            let flatness = outlines.lazy.map(\.cubicTolerance).min() ?? 1
            let paths = try unsafe VectorPath.lent(outlines.map(\.path), by: arena)
            func write(into storage: UnsafeMutableRawPointer?, _ size: Int) throws(RenderingError) -> Int {
                try unsafe RenderingError.written { refusal in withUnsafePointer(to: paths) { paths in unsafe vector_glyph_set_write(paths, flatness, storage, size, refusal) } }
            }
            let size = try write(into: nil, 0)
            let set = try device.buffer(of: UInt8.self, count: size, options: .storageModeShared, label: "GlyphSet")
            let written = try unsafe write(into: set.contents(), size)
            try RenderingError.require(written == size, .unavailable(.plan))
            return set
        }
    }
}

extension GlyphField.Letter {
    fileprivate func glyph(embolden: Float) -> vector_glyph {
        vector_glyph(
            transform: packed_float4x4(rows: transform.columns), color: color, outline: outline, picture: picture, weight: max(0, embolden), shown: appearance.shown, grain: appearance.grain,
            softness: appearance.softness, shift: appearance.shift, blur: appearance.blur)
    }
}

// --- [SHAPING]

extension GlyphField {
    private struct Glyph {
        let run: CTRun
        let range: CFRange
        let path: CGPath?
        let index: Int?

        func draw(in context: CGContext) {
            context.saveGState()
            defer { context.restoreGState() }
            switch path {
            case let path?:
                context.addPath(path)
                context.fillPath()
            case nil:
                context.textPosition = .zero
                context.textMatrix = .identity
                context.setTextDrawingMode(.fill)
                CTRunDraw(run, context, range)
            }
        }
    }

    package static func ranks<Index: Comparable & Hashable>(_ groups: some Sequence<some Collection<Index>>) -> [Index: Int] {
        var parents: [Index: Index] = [:]
        var sizes: [Index: Int] = [:]
        func root(of index: Index) -> Index {
            let parent = parents[index, default: index]
            let top = parent == index ? index : root(of: parent)
            parents[index] = top
            return top
        }
        groups.forEach { group in
            group.first.map { start in
                let first = root(of: start)
                group.dropFirst().forEach { index in
                    let (one, other) = (root(of: first), root(of: index))
                    let (larger, smaller) = sizes[one, default: 1] >= sizes[other, default: 1] ? (one, other) : (other, one)
                    parents[smaller] = larger
                    let extra = smaller == larger ? 0 : sizes[smaller, default: 1]
                    sizes[larger, default: 1] += extra
                }
            }
        }
        let ordered = parents.keys.sorted().map { index in (index: index, root: root(of: index)) }
        let ranks = Dictionary(uniqueKeysWithValues: zip(ordered.lazy.map(\.root).uniqued(), 0...))
        return Dictionary(uniqueKeysWithValues: ordered.map { index, root in (index, ranks[root, default: 0]) })
    }

    static func shaped(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil,
        texelLimit: Int = Int(UInt32.max)
    ) throws(RenderingError) -> [Shaped] {
        try RenderingError.require(rasterScale.isFinite && rasterScale > 0 && (rasterColorSpace?.model ?? .rgb) == .rgb, .parameters)
        let characters = source as NSString
        func indices(_ range: CFRange) -> Range<Int> {
            let (start, length) = (range.location, range.length)
            return start >= 0 && length > 0 && length <= characters.length - start ? start..<(start + length) : 0..<0
        }
        let placed = lines.map { line, transform in
            let valid = indices(CTLineGetStringRange(line))
            let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
            let glyphs = runs.flatMap { run in Self.glyphs(of: run, in: characters, within: indices(CTRunGetStringRange(run)).clamped(to: valid)) }
            return (glyphs: glyphs, transform: transform)
        }
        let ranks = Self.ranks(placed.lazy.flatMap { line in line.glyphs.lazy.compactMap(\.index).map { index in CollectionOfOne(index) } })
        let linear = CGColorSpace.extendedLinearSRGB
        let unavailable = RenderingError.unavailable(.colorSpace(linear as String))
        let space = try RenderingError.require(rasterColorSpace ?? CGColorSpace(name: linear), or: unavailable)
        lazy var tint = unsafe CGColor(colorSpace: space, components: [CGFloat(color.x), CGFloat(color.y), CGFloat(color.z), 1])
        lazy var measuring = try? BitmapLayout.rgba16Float.context(width: 1, height: 1, in: space)
        func bounds(of glyph: Glyph) throws(RenderingError) -> CGRect {
            switch glyph.path {
            case let path?: return path.boundingBoxOfPath
            case nil:
                let context = try RenderingError.require(measuring, or: .unavailable(.bitmapContext(width: 1, height: 1)))
                context.saveGState()
                defer { context.restoreGState() }
                context.scaleBy(x: rasterScale, y: rasterScale)
                context.textMatrix = .identity
                context.textPosition = .zero
                return CTRunGetImageBounds(glyph.run, context, glyph.range)
            }
        }
        var remaining = texelLimit
        return try placed.map { line throws(RenderingError) in
            try line.glyphs.chunked { one, other in one.index != nil && one.index == other.index }.map { cluster throws(RenderingError) -> Shaped? in
                let inked = try cluster.map { glyph throws(RenderingError) in (glyph: glyph, bounds: try bounds(of: glyph)) }.filter { !$0.bounds.isEmpty }
                let paths = inked.compactMap(\.glyph.path)
                let rank = cluster.first?.index.flatMap { index in ranks[index] }
                switch paths.first {
                case nil where inked.isEmpty: return nil
                case let first? where paths.count == inked.count:
                    return Shaped(shape: .outline(GlyphOutline(path: paths.dropFirst().reduce(first) { whole, next in whole.union(next) })), transform: line.transform, rank: rank)
                default:
                    let bounds = inked.reduce(CGRect.null) { whole, next in whole.union(next.bounds) }
                    let ink = try RenderingError.require(tint, or: unavailable)
                    let bitmap = try bitmap(in: bounds, scale: rasterScale, space: space, remaining: &remaining) { context in
                        context.setFillColor(ink)
                        inked.forEach { glyph, _ in glyph.draw(in: context) }
                    }
                    return Shaped(shape: .bitmap(bitmap), transform: line.transform, rank: rank)
                }
            }.compactMap(\.self)
        }.flatMap(\.self)
    }

    static func bitmap(in bounds: CGRect, scale: CGFloat, space: CGColorSpace, remaining: inout Int, draw: (CGContext) -> Void) throws(RenderingError) -> Bitmap {
        try RenderingError.require(scale.isFinite && scale > 0 && space.model == .rgb && !bounds.isEmpty && !bounds.isInfinite, .parameters)
        let area = bounds.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.insetBy(dx: -1, dy: -1)
        let frame = SIMD4(Float(area.minX / scale), Float(area.minY / scale), Float(area.width / scale), Float(area.height / scale))
        let size = SIMD2(UInt32(exactly: area.width) ?? 0, UInt32(exactly: area.height) ?? 0)
        let (width, height) = (Int(size.x), Int(size.y))
        try RenderingError.require(size.min() > 0 && frame.isFinite, .parameters)
        try RenderingError.require(width <= remaining / height, .capacity(width, limit: remaining / height))
        remaining -= width * height
        let context = try BitmapLayout.rgba16Float.context(width: width, height: height, in: space)
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: -area.minX, y: -area.minY)
        context.scaleBy(x: scale, y: scale)
        draw(context)
        let data = try unsafe RenderingError.require(context.data, or: .unavailable(.bitmapContext(width: width, height: height)))
        let rowBytes = width * MemoryLayout<SIMD4<Float16>>.stride
        var pixels = [SIMD4<Float16>](repeating: .zero, count: width * height)
        withExtendedLifetime(context) {
            pixels.withUnsafeMutableBytes { output in
                (0..<height).forEach { row in
                    let source = unsafe UnsafeRawBufferPointer(start: data.advanced(by: row * context.bytesPerRow), count: rowBytes)
                    unsafe UnsafeMutableRawBufferPointer(rebasing: output[row * rowBytes..<(row + 1) * rowBytes]).copyMemory(from: source)
                }
            }
        }
        return Bitmap(bounds: frame, size: size, pixels: pixels)
    }

    private static func glyphs(of run: CTRun, in characters: NSString, within valid: Range<Int>) -> [Glyph] {
        defer { extendLifetime(run) }
        let (attributes, count) = (CTRunGetAttributes(run) as NSDictionary, CTRunGetGlyphCount(run))
        let font = attributes[kCTFontAttributeName as String].map { font in unsafe unsafeDowncast(font as AnyObject, to: CTFont.self) }
        let isPainted = attributes[kCTAdaptiveImageProviderAttributeName as String] != nil || font.map { font in CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) } == true
        let range = CFRange(location: 0, length: count)
        let matrix = CTRunGetTextMatrix(run)
        return count == 0
            ? []
            : RecordArena.with { arena in
                func column<Row: BitwiseCopyable>(_ pointer: UnsafePointer<Row>?, _ load: (UnsafeMutablePointer<Row>) -> Void) -> UnsafePointer<Row> {
                    switch unsafe pointer {
                    case let pointer?: return unsafe pointer
                    case nil:
                        let rows: UnsafeMutablePointer<Row> = unsafe arena.rows(count)
                        unsafe load(rows)
                        return unsafe UnsafePointer(rows)
                    }
                }
                let glyphs = unsafe column(CTRunGetGlyphsPtr(run)) { rows in unsafe CTRunGetGlyphs(run, range, rows) }
                let positions = unsafe column(CTRunGetPositionsPtr(run)) { rows in unsafe CTRunGetPositions(run, range, rows) }
                let indices = unsafe column(CTRunGetStringIndicesPtr(run)) { rows in unsafe CTRunGetStringIndices(run, range, rows) }
                return (0..<count).compactMap { offset in
                    let index = unsafe indices[offset]
                    let character = valid.contains(index) ? characters.rangeOfComposedCharacterSequence(at: index) : nil
                    var placement = matrix
                    let position = unsafe positions[offset]
                    (placement.tx, placement.ty) = (position.x, position.y)
                    let path = isPainted ? nil : font.flatMap { font in unsafe CTFontCreatePathForGlyph(font, glyphs[offset], &placement) }.flatMap { path in path.isEmpty ? nil : path }
                    let isBreak = character.map { range in characters.substring(with: range).allSatisfy(\.isNewline) } ?? false
                    return isBreak ? nil : Glyph(run: run, range: CFRange(location: offset, length: 1), path: path, index: character?.location)
                }
            }
    }
}
