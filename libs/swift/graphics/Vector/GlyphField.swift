internal import Algorithms
internal import Concurrency
internal import Containers
public import CoreGraphics
public import CoreText
internal import Encoding
public import Foundation
internal import Imaging
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
internal import OrderedCollections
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

    public struct Letter: Sendable {
        public var transform: simd_float4x4
        public var color: SIMD4<Float>
        public var appearance = Appearance()
        public let rank: Int?

        fileprivate let tables: Tables
        fileprivate let origin: CGPoint
        fileprivate let shape: Shape<UInt32, UInt32>
    }

    @MemberwiseInit(.fileprivate) fileprivate final class Tables: Sendable {
        let outlines: any MTLBuffer
        let pictures: any MTLBuffer
        let texels: any MTLBuffer
    }

    struct Bitmap: Sendable {
        let bounds: SIMD4<Double>
        let size: SIMD2<UInt32>
        let pixels: [SIMD4<Float16>]

        fileprivate func write(into texels: inout OutputSpan<SIMD4<Float16>>) -> vector_glyph_picture {
            let first = texels.count
            unsafe texels.withUnsafeMutableBufferPointer { storage, count in count = unsafe storage[first...].initialize(fromContentsOf: pixels) }
            return vector_glyph_picture(bounds: SIMD4(lowHalf: .zero, highHalf: SIMD2<Float>(bounds.highHalf)), width: size.x, height: size.y, first_texel: UInt32(first))
        }
    }

    enum Shape<Outline: Sendable, Picture: Sendable>: Sendable {
        case outline(Outline)
        case bitmap(Picture)
    }

    struct Shaped: Sendable {
        let shape: Shape<GlyphOutline, Bitmap>
        let origin: CGPoint
        let transform: simd_float4x4
        let rank: Int?
    }

    public var letters: [Letter]
}

// --- [DRAWING] -------------------------------------------------------------------------

extension GlyphField {
    public init(_ glyphs: [(outline: GlyphOutline, clipTransform: simd_float4x4)], color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) {
        try self.init(glyphs.enumerated().lazy.map { rank, glyph in Shaped(shape: .outline(glyph.outline), origin: .zero, transform: glyph.clipTransform, rank: rank) }, color: color, on: device)
    }

    public init(
        _ text: NSAttributedString, in path: CGPath? = nil, clipTransform: simd_float4x4, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil, on device: any MTLDevice
    ) throws(RenderingError) {
        try RenderingError.checkCancellation()
        let all = CFRange(location: 0, length: 0)
        let frame = path.map { CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(text), all, $0, nil) }
        let lines =
            try frame.map { frame throws(RenderingError) in try RenderingError.require(CTFrameGetLines(frame) as? [CTLine], or: .unavailable(.plan)) } ?? [CTLineCreateWithAttributedString(text)]
        let origins = (lines.isEmpty ? nil : frame).map { frame in
            let base = CTFrameGetPath(frame).boundingBoxOfPath.origin
            var origins = [CGPoint](repeating: .zero, count: lines.count)
            unsafe CTFrameGetLineOrigins(frame, all, &origins)
            return origins.lazy.map { CGPoint(x: base.x + $0.x, y: base.y + $0.y) }
        }
        let glyphs = try Self.shaped(
            in: lines.map { ($0, clipTransform) }, source: text.string, color: color, rasterScale: rasterScale, rasterColorSpace: rasterColorSpace, texelLimit: device.glyphTexelLimit,
            origin: { origins?[$0] ?? .zero })
        try self.init(glyphs, color: color, on: device)
    }

    public init(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil, on device: any MTLDevice
    ) throws(RenderingError) {
        let glyphs = try Self.shaped(in: lines, source: source, color: color, rasterScale: rasterScale, rasterColorSpace: rasterColorSpace, texelLimit: device.glyphTexelLimit)
        try self.init(glyphs, color: color, on: device)
    }

    private init(_ shaped: some Collection<Shaped>, color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) {
        try RenderingError.checkCancellation()
        _ = try UInt32(rows: shaped.count)
        var paths: OrderedSet<VectorPath> = []
        var flatness = Float.infinity
        var bitmaps: [Bitmap] = []
        let drawn = shaped.compactMap { glyph -> (transform: simd_float4x4, rank: Int?, origin: CGPoint, shape: Shape<UInt32, UInt32>)? in
            let row: Shape<UInt32, UInt32>
            switch glyph.shape {
            case .outline(let outline) where outline.path.verbs.isEmpty: return nil
            case .outline(let outline):
                flatness = min(flatness, outline.cubicTolerance)
                row = .outline(UInt32(paths.append(outline.path).index))
            case .bitmap(let bitmap):
                row = .bitmap(UInt32(bitmaps.endIndex))
                bitmaps.append(bitmap)
            }
            return (glyph.transform, glyph.rank, glyph.origin, row)
        }
        let outlines = try paths.isEmpty ? nil : Self.written(paths.elements, flatness: flatness, on: device)
        let count = bitmaps.reduce(0) { total, bitmap in total + bitmap.pixels.count }
        let texels = try bitmaps.isEmpty ? nil : device.buffer(of: SIMD4<Float16>.self, count: count, options: .storageModeShared, label: "GlyphTexels")
        let pictures = try texels.map { buffer throws(RenderingError) in
            try device.buffer(writing: bitmaps.count, as: vector_glyph_picture.self, label: "GlyphPictures") { rows throws(RenderingError) in
                try unsafe buffer.initialize(as: SIMD4<Float16>.self) { texels in bitmaps.forEach { rows.append($0.write(into: &texels)) } }
            }
        }
        letters =
            (outlines ?? texels).map { set in
                let tables = Tables(outlines: set, pictures: pictures ?? set, texels: texels ?? set)
                return drawn.map { Letter(transform: $0.transform, color: color, rank: $0.rank, tables: tables, origin: $0.origin, shape: $0.shape) }
            } ?? []
    }

    public func pass(into target: any MTLTexture, embolden: Float = 0, load: MTLLoadAction = .load) -> Pass {
        let visible = letters.filter { $0.appearance.shown > 0 }
        let limit = min(Int(UInt32.max), target.device.maxBufferLength / MemoryLayout<vector_glyph>.stride)
        let runs = visible.lazy.chunked { previous, next in previous.tables === next.tables }.flatMap { $0.chunks(ofCount: limit) }
        let viewport = SIMD2<Float>(target.extent)
        return .render(into: target, load: load, label: "Glyphs") {
            runs.map { run -> Pass.RenderCommand in
                let tables = run[run.startIndex].tables
                let glyphs = run.map { $0.glyph(embolden: embolden) }
                return .draw(
                    .functions(vertex: "vector_glyph_vertex", fragment: "vector_glyph_fragment", library: .bundle(VectorScene.shaders), blendModes: [.premultipliedAlpha]),
                    .primitives(.triangleStrip, vertexCount: 4, instances: glyphs.count), vertexBindings: [.buffer(3): .value(viewport)], fragmentBindings: [.buffer(3): .buffer(tables.texels)],
                    sharedBindings: Pass.bindings(buffers: [.array(glyphs), .buffer(tables.outlines), .buffer(tables.pictures)]))
            }
        }
    }

    private static func written(_ outlines: [VectorPath], flatness: Float, on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        try RecordArena.with { arena throws(RenderingError) in
            try unsafe VectorPath.withPaths(outlines, by: arena) { paths throws(RenderingError) in
                func write(into storage: UnsafeMutableRawBufferPointer? = nil) throws(RenderingError) -> Int {
                    try RenderingError.checkCancellation()
                    return try unsafe RenderingError.written { refusal in unsafe vector_glyph_set_write(&paths, flatness, storage?.baseAddress, storage?.count ?? 0, refusal) }
                }
                let size = try write()
                let set = try device.buffer(of: UInt8.self, count: size, options: .storageModeShared, label: "GlyphSet")
                let written = try unsafe set.withMutableBytes { region throws(RenderingError) in try region.withUnsafeMutableBytes { bytes throws(RenderingError) in try unsafe write(into: bytes) } }
                try RenderingError.require(written == size, .unavailable(.plan))
                return set
            }
        }
    }
}

extension MTLDevice { fileprivate var glyphTexelLimit: Int { min(Int(UInt32.max), maxBufferLength / MemoryLayout<SIMD4<Float16>>.stride) } }

extension GlyphField.Letter {
    fileprivate func glyph(embolden: Float) -> vector_glyph {
        let absent = UInt32(vector_shape.absent_index)
        let (outline, picture) =
            switch shape {
            case .outline(let row): (row, absent)
            case .bitmap(let row): (absent, row)
            }
        let (x, y, z, w) = transform.columns
        lazy var offset = SIMD4<Double>(w).addingProduct(SIMD4<Double>(x), Double(origin.x)).addingProduct(SIMD4<Double>(y), Double(origin.y))
        let placed = origin == .zero ? w : SIMD4<Float>(offset)
        return vector_glyph(
            transform: packed_float4x4(rows: (x, y, z, placed)), color: color, outline: outline, picture: picture, weight: max(0, embolden), shown: appearance.shown, grain: appearance.grain,
            softness: appearance.softness, shift: appearance.shift, blur: appearance.blur)
    }
}

// --- [SHAPING] -------------------------------------------------------------------------

extension GlyphField {
    private struct OutlineKey: Hashable {
        let font: ObjectIdentifier
        let glyph: CGGlyph
        let matrix: CGAffineTransform
    }

    private struct Glyph {
        let run: CTRun
        let range: CFRange
        let font: CTFont?
        let id: CGGlyph
        let matrix: CGAffineTransform
        let position: CGPoint
        let index: Int?

        func path(relativeTo anchor: CGPoint) -> CGPath? {
            var local = matrix
            (local.tx, local.ty) = (position.x - anchor.x, position.y - anchor.y)
            return font?.path(for: id, transform: local).flatMap { $0.isEmpty ? nil : $0 }
        }

        func draw(_ path: CGPath?, at origin: CGPoint, baseline: CGPoint, in context: CGContext) {
            context.saveGState()
            defer { context.restoreGState() }
            switch path {
            case let path?:
                context.translateBy(x: origin.x, y: origin.y)
                context.beginPath()
                context.addPath(path)
                context.fillPath()
            case nil:
                context.textMatrix = .identity
                context.textPosition = baseline
                context.setTextDrawingMode(.fill)
                CTRunDraw(run, context, range)
            }
        }
    }

    package static func ranks<Index: Comparable & Hashable>(_ groups: some Sequence<some Collection<Index>>) -> [Index: Int] {
        var links: [Int: (root: Int, size: Int)] = [:]
        func component(_ group: Int) -> (root: Int, size: Int) {
            let node = links[group] ?? (root: group, size: 1)
            let found = node.root == group ? node : component(node.root)
            links[group]?.root = found.root
            return found
        }
        func join(_ one: Int, _ other: Int) -> Int {
            let (a, b) = (component(one), component(other))
            let root = a.size >= b.size ? a.root : b.root
            let merged = (root, a.root == b.root ? a.size : a.size + b.size)
            links[a.root] = merged
            links[b.root] = merged
            return root
        }
        let members = groups.enumerated().lazy.flatMap { group, indices in indices.lazy.map { ($0, group) } }
        let owners = Dictionary(members, uniquingKeysWith: join)
        var order: OrderedSet<Int> = []
        let ordered = owners.sorted { earlier, later in earlier.key < later.key }
        return Dictionary(uniqueKeysWithValues: ordered.lazy.map { index, group in (index, order.append(component(group).root).index) })
    }

    static func shaped(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil,
        texelLimit: Int = Int(UInt32.max), origin: (Int) -> CGPoint = { _ in .zero }
    ) throws(RenderingError) -> [Shaped] {
        try RenderingError.require(rasterScale.isFinite && rasterScale > 0 && (rasterColorSpace?.model ?? .rgb) == .rgb, .parameters)
        let characters = source as NSString
        func indices(_ range: CFRange) -> Range<Int> {
            let (start, length) = (range.location, range.length)
            return start >= 0 && length > 0 && length <= characters.length - start ? start..<(start + length) : 0..<0
        }
        let placed = try lines.enumerated().map { offset, line throws(RenderingError) in
            try RenderingError.checkCancellation()
            let valid = indices(CTLineGetStringRange(line.line))
            let runs = try RenderingError.require(CTLineGetGlyphRuns(line.line) as? [CTRun], or: .unavailable(.plan))
            let glyphs = runs.flatMap { run in Self.glyphs(of: run, in: characters, within: indices(CTRunGetStringRange(run)).clamped(to: valid)) }
            return (glyphs: glyphs, transform: line.clipTransform, baseline: origin(offset))
        }
        var ranks = OrderedSet(placed.lazy.flatMap { $0.glyphs.lazy.compactMap(\.index) })
        ranks.sort()
        let linear = CGColorSpace.extendedLinearSRGB
        let unavailable = RenderingError.unavailable(.colorSpace(linear as String))
        let space = try RenderingError.require(rasterColorSpace ?? CGColorSpace(name: linear), or: unavailable)
        lazy var tint = unsafe CGColor(colorSpace: space, components: [CGFloat(color.x), CGFloat(color.y), CGFloat(color.z), 1])
        lazy var measuring = Result { () throws(RenderingError) in
            let context = try BitmapLayout.rgba16Float.context(width: 1, height: 1, in: space)
            context.scaleBy(x: rasterScale, y: rasterScale)
            context.textMatrix = .identity
            return context
        }
        var remaining = texelLimit
        var outlines = BoundedCache<OutlineKey, GlyphOutline?>(capacity: placed.lazy.map(\.glyphs.count).max() ?? 0)
        func shape(_ cluster: ArraySlice<Glyph>, transform: simd_float4x4, baseline: CGPoint) throws(RenderingError) -> Shaped? {
            try RenderingError.checkCancellation()
            let first = cluster[cluster.startIndex]
            let rank = first.index.flatMap(ranks.firstIndex(of:))
            let anchor = first.position
            let origin = CGPoint(x: baseline.x + anchor.x, y: baseline.y + anchor.y)
            func drawn(_ outline: GlyphOutline) -> Shaped? { outline.path.verbs.isEmpty ? nil : Shaped(shape: .outline(outline), origin: origin, transform: transform, rank: rank) }
            let single = cluster.count == 1
            let cached = (single ? first.font : nil).flatMap { font in
                let key = OutlineKey(font: ObjectIdentifier(font), glyph: first.id, matrix: first.matrix)
                return outlines.value(forKey: key) { first.path(relativeTo: anchor).map { GlyphOutline(path: $0) } }
            }
            switch cached {
            case let outline?: return drawn(outline)
            case nil:
                let inked = try cluster.map { glyph throws(RenderingError) in
                    let path = single ? nil : glyph.path(relativeTo: anchor)
                    let bounds: CGRect
                    switch path {
                    case let path?: bounds = path.boundingBoxOfPath.offsetBy(dx: origin.x, dy: origin.y)
                    case nil:
                        let context = try measuring.get()
                        context.textPosition = baseline
                        bounds = CTRunGetImageBounds(glyph.run, context, glyph.range)
                    }
                    return (glyph: glyph, path: path, bounds: bounds)
                }.filter { !$0.bounds.isEmpty }
                let paths = inked.compactMap(\.path)
                switch paths.first {
                case nil where inked.isEmpty: return nil
                case let first? where paths.count == inked.count:
                    let union = paths.dropFirst().reduce(first) { outline, path in outline.union(path) }
                    return drawn(GlyphOutline(path: union))
                default:
                    let bounds = inked.reduce(CGRect.null) { bounds, glyph in bounds.union(glyph.bounds) }
                    let ink = try RenderingError.require(tint, or: unavailable)
                    let image = try bitmap(in: bounds, scale: rasterScale, space: space, remaining: &remaining) { context in
                        context.setFillColor(ink)
                        inked.forEach { glyph, path, _ in glyph.draw(path, at: origin, baseline: baseline, in: context) }
                    }
                    let corner = CGPoint(x: image.bounds.x, y: image.bounds.y)
                    return Shaped(shape: .bitmap(image), origin: corner, transform: transform, rank: rank)
                }
            }
        }
        let clusters = placed.lazy.flatMap { line in line.glyphs.lazy.chunked { previous, next in previous.index != nil && previous.index == next.index }.map { ($0, line.transform, line.baseline) } }
        return try clusters.map(shape).compactMap(\.self)
    }

    static func bitmap(in bounds: CGRect, scale: CGFloat, space: CGColorSpace, remaining: inout Int, draw: (CGContext) -> Void) throws(RenderingError) -> Bitmap {
        try RenderingError.require(scale.isFinite && scale > 0 && space.model == .rgb && !bounds.isEmpty && !bounds.isInfinite, .parameters)
        let area = bounds.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.insetBy(dx: -1, dy: -1)
        let frame = SIMD4<Double>(Double(area.minX), Double(area.minY), Double(area.width), Double(area.height)) / Double(scale)
        let size = SIMD2(UInt32(exactly: area.width) ?? 0, UInt32(exactly: area.height) ?? 0)
        let (width, height) = (Int(size.x), Int(size.y))
        let extent = SIMD2<Float>(frame.highHalf)
        try RenderingError.require(size.min() > 0 && frame.isFinite && extent.isFinite && extent.min() > 0, .parameters)
        try RenderingError.require(width <= remaining / height, .capacity(width, limit: remaining / height))
        let context = try BitmapLayout.rgba16Float.context(width: width, height: height, in: space)
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: -area.minX, y: -area.minY)
        context.scaleBy(x: scale, y: scale)
        draw(context)
        let data = try unsafe RenderingError.require(context.data, or: .unavailable(.bitmapContext(width: width, height: height)))
        defer { extendLifetime(context) }
        let pixels = unsafe [SIMD4<Float16>](unsafeUninitializedCapacity: width * height) { texels, count in
            let output = UnsafeMutableRawBufferPointer(texels)
            unsafe output.copyMemory(from: UnsafeRawBufferPointer(start: data, count: output.count))
            count = texels.count
        }
        remaining -= pixels.count
        return Bitmap(bounds: frame, size: size, pixels: pixels)
    }

    private static func glyphs(of run: CTRun, in characters: NSString, within valid: Range<Int>) -> [Glyph] {
        defer { extendLifetime(run) }
        let (attributes, count) = (CTRunGetAttributes(run) as? [String: Any] ?? [:], CTRunGetGlyphCount(run))
        let font = attributes[kCTFontAttributeName as String].flatMap { value -> CTFont? in
            let font = value as AnyObject
            return unsafe CFGetTypeID(font) == CTFontGetTypeID() ? unsafeDowncast(font, to: CTFont.self) : nil
        }
        let painted = attributes[kCTAdaptiveImageProviderAttributeName as String] != nil || font.map { CTFontGetSymbolicTraits($0).contains(.traitColorGlyphs) } == true
        var matrix = CTRunGetTextMatrix(run)
        (matrix.tx, matrix.ty) = (0, 0)
        let range = CFRange(location: 0, length: count)
        let breaks = CharacterSet.newlines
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
                    let start = valid.contains(index) ? characters.rangeOfComposedCharacterSequence(at: index).location : nil
                    let isBreak = start.flatMap { Unicode.Scalar(characters.character(at: $0)) }.map(breaks.contains) ?? false
                    return unsafe isBreak
                        ? nil : Glyph(run: run, range: CFRange(location: offset, length: 1), font: painted ? nil : font, id: glyphs[offset], matrix: matrix, position: positions[offset], index: start)
                }
            }
    }
}
