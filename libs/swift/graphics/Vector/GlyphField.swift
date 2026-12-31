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

    fileprivate struct Tables: Sendable {
        let outlines: any MTLBuffer
        let pictures: any MTLBuffer
        let texels: any MTLBuffer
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
        let (shapes, bitmaps) = (Array(drawn.compactMap(\.shape.outline).uniqued()), drawn.compactMap(\.shape.bitmap))
        let texels = try device.buffer(copying: bitmaps.flatMap(\.pixels).span, label: "GlyphTexels")
        let framed = zip(bitmaps, bitmaps.map(\.pixels.count).offsets).map { bitmap, first in
            vector_glyph_picture(bounds: bitmap.bounds, width: bitmap.size.x, height: bitmap.size.y, first_texel: UInt32(first))
        }
        let tables = Tables(outlines: try Self.written(shapes, on: device), pictures: try device.buffer(copying: framed.span, label: "GlyphPictures"), texels: texels)
        let places = Dictionary(uniqueKeysWithValues: zip(shapes, UInt32.zero...))
        let pictures = drawn.reductions(UInt32.zero) { count, glyph in glyph.shape.bitmap == nil ? count : count + 1 }
        let absent = UInt32(vector_shape.absent_index)
        letters = zip(drawn, pictures).map { glyph, picture in
            let outline = glyph.shape.outline.flatMap { outline in places[outline] }
            return Letter(transform: glyph.transform, color: color, rank: glyph.rank, tables: tables, outline: outline ?? absent, picture: outline == nil ? picture : absent)
        }
    }

    public func pass(into target: any MTLTexture, embolden: Float = 0, load: MTLLoadAction = .load) -> Pass {
        let runs = letters.filter { letter in letter.appearance.shown > 0 }.chunked { one, other in one.tables.outlines === other.tables.outlines }
        return .render(into: target, load: load, label: "Glyphs") {
            runs.map { run -> Pass.RenderCommand in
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
            let paths = unsafe VectorPath.lent(outlines.map(\.path), by: arena)
            func write(into storage: UnsafeMutableRawPointer?, _ size: Int) throws(RenderingError) -> Int {
                try unsafe RenderingError.written { refusal in withUnsafePointer(to: paths) { paths in unsafe vector_glyph_set_write(paths, flatness, storage, size, refusal) } }
            }
            let size = try write(into: nil, 0)
            let set = try device.buffer(of: UInt8.self, count: size, options: .storageModeShared, label: "GlyphSet")
            _ = try unsafe write(into: set.contents(), size)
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
                context.textMatrix = .identity
                CTRunDraw(run, context, range)
            }
        }
    }

    package static func ranks<Index: Comparable & Hashable>(_ groups: some Sequence<[Index]>) -> [Index: Int] {
        var parents: [Index: Index] = [:]
        func root(of index: Index) -> Index {
            let parent = parents[index, default: index]
            let top = parent == index ? index : root(of: parent)
            parents[index] = top
            return top
        }
        groups.forEach { group in
            group.forEach { index in
                let (one, other) = (root(of: group[0]), root(of: index))
                parents[max(one, other)] = min(one, other)
            }
        }
        let ordered = parents.keys.map { index in (index: index, root: root(of: index)) }
        let ranks = Dictionary(uniqueKeysWithValues: zip(Set(ordered.map(\.root)).sorted(), 0...))
        return Dictionary(uniqueKeysWithValues: ordered.map { index, root in (index, ranks[root, default: 0]) })
    }

    static func shaped(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil,
        texelLimit: Int = Int(UInt32.max)
    ) throws(RenderingError) -> [Shaped] {
        try RenderingError.require(rasterScale.isFinite && rasterScale > 0 && (rasterColorSpace?.model ?? .rgb) == .rgb, .parameters)
        let characters = source as NSString
        let placed = lines.map { line, transform in (glyphs: (CTLineGetGlyphRuns(line) as? [CTRun] ?? []).flatMap { run in glyphs(of: run, in: characters) }, transform: transform) }
        let ranks = ranks(placed.lazy.flatMap { line in line.glyphs.lazy.compactMap(\.index).map { index in [index] } })
        let linear = CGColorSpace.extendedLinearSRGB
        let unavailable = RenderingError.unavailable(.colorSpace(linear as String))
        let space = try RenderingError.require(rasterColorSpace ?? CGColorSpace(name: linear), or: unavailable)
        let ink = try unsafe RenderingError.require(CGColor(colorSpace: space, components: [CGFloat(color.x), CGFloat(color.y), CGFloat(color.z), 1]), or: unavailable)
        var remaining = texelLimit
        return try placed.map { line throws(RenderingError) in
            try line.glyphs.chunked { one, other in one.index != nil && one.index == other.index }.map { cluster throws(RenderingError) -> Shaped? in
                let inked = cluster.map { glyph in (glyph: glyph, bounds: glyph.path?.boundingBoxOfPath ?? CTRunGetImageBounds(glyph.run, nil, glyph.range)) }.filter { !$0.bounds.isEmpty }
                let paths = inked.compactMap(\.glyph.path)
                let rank = cluster.first?.index.flatMap { index in ranks[index] }
                switch paths.first {
                case nil where inked.isEmpty: return nil
                case let first? where paths.count == inked.count:
                    return Shaped(shape: .outline(GlyphOutline(path: paths.dropFirst().reduce(first) { whole, next in whole.union(next) })), transform: line.transform, rank: rank)
                default:
                    let bounds = inked.reduce(CGRect.null) { whole, next in whole.union(next.bounds) }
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
        let area = bounds.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.insetBy(dx: -1, dy: -1)
        let size = SIMD2(UInt32(exactly: area.width) ?? 0, UInt32(exactly: area.height) ?? 0)
        let (width, height) = (Int(size.x), Int(size.y))
        try RenderingError.require(size.min() > 0, .parameters)
        try RenderingError.require(width <= remaining / height, .capacity(width, limit: remaining / height))
        remaining -= width * height
        let context = try BitmapLayout.rgba16Float.context(width: width, height: height, in: space)
        context.clear(CGRect(x: 0, y: 0, width: width, height: height))
        context.translateBy(x: -area.minX, y: -area.minY)
        context.scaleBy(x: scale, y: scale)
        draw(context)
        let data = try unsafe RenderingError.require(context.data, or: .unavailable(.bitmapContext(width: width, height: height)))
        let pixels: [SIMD4<Float16>] = withExtendedLifetime(context) { unsafe Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: SIMD4<Float16>.self), count: width * height)) }
        return Bitmap(bounds: SIMD4(Float(area.minX / scale), Float(area.minY / scale), Float(area.width / scale), Float(area.height / scale)), size: size, pixels: pixels)
    }

    private static func glyphs(of run: CTRun, in characters: NSString) -> [Glyph] {
        let (attributes, count) = (CTRunGetAttributes(run) as NSDictionary, CTRunGetGlyphCount(run))
        let font = attributes[kCTFontAttributeName as String].map { font in unsafe unsafeDowncast(font as AnyObject, to: CTFont.self) }
        let isPainted = attributes[kCTAdaptiveImageProviderAttributeName as String] != nil || font.map { font in CTFontGetSymbolicTraits(font).contains(.traitColorGlyphs) } == true
        let range = CFRange(location: 0, length: count)
        var glyphs = [CGGlyph](repeating: 0, count: count)
        var positions = Array(repeating: CGPoint.zero, count: count)
        var indices = Array(repeating: kCFNotFound, count: count)
        unsafe CTRunGetGlyphs(run, range, &glyphs)
        unsafe CTRunGetPositions(run, range, &positions)
        unsafe CTRunGetStringIndices(run, range, &indices)
        return indices.indices.compactMap { offset in
            let character = (0..<characters.length).contains(indices[offset]) ? characters.rangeOfComposedCharacterSequence(at: indices[offset]) : nil
            var placement = CTRunGetTextMatrix(run)
            (placement.tx, placement.ty) = (positions[offset].x, positions[offset].y)
            let path = isPainted ? nil : font.flatMap { font in unsafe CTFontCreatePathForGlyph(font, glyphs[offset], &placement) }.flatMap { path in path.isEmpty ? nil : path }
            let isBreak = character.map { range in characters.substring(with: range).allSatisfy(\.isNewline) } ?? false
            return isBreak ? nil : Glyph(run: run, range: CFRange(location: offset, length: 1), path: path, index: character?.location)
        }
    }
}
