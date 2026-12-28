internal import Algorithms
public import CoreGraphics
public import CoreText
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import SchedulingLayout
internal import ShadingLayout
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

        var outline: GlyphOutline? {
            switch self {
            case .outline(let outline): outline
            case .bitmap: nil
            }
        }

        var bitmap: Bitmap? {
            switch self {
            case .outline: nil
            case .bitmap(let bitmap): bitmap
            }
        }
    }

    struct Shaped: Sendable {
        let shape: Shape
        let transform: simd_float4x4
        let rank: Int?
    }

    public var letters: [Letter]
    private let outlines: any MTLBuffer
    private let pictures: any MTLBuffer
    private let texels: any MTLBuffer
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension GlyphField {
    public init(_ glyphs: [(outline: GlyphOutline, clipTransform: simd_float4x4)], color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) {
        try self.init(glyphs.enumerated().map { rank, glyph in Shaped(shape: .outline(glyph.outline), transform: glyph.clipTransform, rank: rank) }, color: color, on: device)
    }

    public init(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil, on device: any MTLDevice
    ) throws(RenderingError) { try self.init(Self.shaped(in: lines, source: source, color: color, rasterScale: rasterScale, rasterColorSpace: rasterColorSpace), color: color, on: device) }

    private init(_ shaped: [Shaped], color: SIMD4<Float>, on device: any MTLDevice) throws(RenderingError) {
        let drawn = shaped.filter { glyph in glyph.shape.outline?.path.verbs.isEmpty != true }
        let (shapes, bitmaps) = (Array(drawn.compactMap(\.shape.outline).uniqued()), drawn.compactMap(\.shape.bitmap))
        let places = Dictionary(uniqueKeysWithValues: zip(shapes, UInt32.zero...))
        let firsts = bitmaps.reductions(0) { offset, bitmap in offset + bitmap.pixels.count }
        let limit = min(Int(UInt32.max), device.maxBufferLength / MemoryLayout<SIMD4<Float16>>.stride)
        let needed = firsts.last ?? 0
        try RenderingError.require(needed <= limit, .capacity(needed, limit: limit))
        let framed = zip(bitmaps, firsts).map { bitmap, first in vector_glyph_picture(bounds: bitmap.bounds, width: bitmap.size.x, height: bitmap.size.y, first_texel: UInt32(first)) }
        let numbers = drawn.reductions(UInt32.zero) { count, glyph in glyph.shape.bitmap == nil ? count : count + 1 }
        letters = zip(drawn, numbers).map { glyph, picture in
            let outline = glyph.shape.outline.flatMap { outline in places[outline] } ?? UInt32(vector_shape.absentIndex)
            return Letter(transform: glyph.transform, color: color, rank: glyph.rank, outline: outline, picture: picture)
        }
        outlines = try Self.written(shapes, on: device)
        pictures = try device.buffer(copying: framed.span, label: "GlyphPictures")
        texels = try device.buffer(copying: bitmaps.flatMap(\.pixels).span, label: "GlyphTexels")
    }

    public func pass(into target: any MTLTexture, embolden: Float = 0, load: MTLLoadAction = .load) -> Pass {
        let glyphs = letters.filter { letter in letter.appearance.shown > 0 }.map { letter in
            let (axes, seen) = (letter.transform.columns, letter.appearance)
            return vector_glyph(
                transform: metal_packed_float4x4(rows: (axes.0, axes.1, axes.2, axes.3)), color: letter.color, outline: letter.outline, picture: letter.picture, weight: max(0, embolden),
                shown: seen.shown, grain: seen.grain, softness: seen.softness, shift: seen.shift, blur: seen.blur)
        }
        return .render(into: target, load: load, label: "Glyphs") {
            glyphs.isEmpty
                ? []
                : [
                    Pass.RenderCommand.draw(
                        .functions(vertex: "vector_glyph_vertex", fragment: "vector_glyph_fragment", library: .bundle(VectorScene.shaders), blendModes: [.premultipliedAlpha]),
                        .primitives(.triangleStrip, vertexCount: 4, instances: glyphs.count), vertexBindings: [.buffer(3): .value(SIMD2(Float(target.width), Float(target.height)))],
                        fragmentBindings: [.buffer(3): .buffer(texels)], sharedBindings: [.buffer(0): .array(glyphs), .buffer(1): .buffer(outlines), .buffer(2): .buffer(pictures)])
                ]
        }
    }

    private static func written(_ outlines: [GlyphOutline], on device: any MTLDevice) throws(RenderingError) -> any MTLBuffer {
        let arena = RecordArena()
        defer { withExtendedLifetime(arena) {} }
        let flatness = outlines.lazy.map(\.cubicTolerance).min() ?? 1
        func write(into storage: UnsafeMutableRawPointer?, _ size: Int) throws(RenderingError) -> Int {
            var refusal = unsafe scheduling_refusal()
            let written = unsafe withUnsafePointer(to: VectorPath.lent(outlines.map(\.path), by: arena)) { paths in
                unsafe vector_glyph_set_write(paths, flatness, storage, size, &refusal)
            }
            switch written {
            case 0: throw unsafe RenderingError(refusal)
            default: return written
            }
        }
        let size = try unsafe write(into: nil, 0)
        let set = try device.buffer(of: UInt8.self, count: size, options: .storageModeShared, label: "GlyphSet")
        _ = try unsafe write(into: set.contents(), size)
        return set
    }
}

// --- [SHAPING] -------------------------------------------------------------------------

extension GlyphField {
    package static func ranks<Index: Comparable & Hashable>(_ ranges: some Sequence<ClosedRange<Index>>) -> [Index: Int] {
        let ordered = ranges.sorted { earlier, later in earlier.lowerBound < later.lowerBound }
        let ends = ordered.lazy.map(\.upperBound).reductions(max)
        let steps = zip(ends, ordered.dropFirst()).map { end, next in end < next.lowerBound ? 1 : 0 }
        return Dictionary(zip(ordered.lazy.map(\.lowerBound), steps.reductions(0, +)), uniquingKeysWith: { first, _ in first })
    }

    static func shaped(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil
    ) throws(RenderingError) -> [Shaped] {
        try RenderingError.require(rasterScale.isFinite && rasterScale > 0 && (rasterColorSpace?.model ?? .rgb) == .rgb, .parameters)
        let characters = source as NSString
        try RenderingError.require(
            lines.allSatisfy { entry in
                let range = CTLineGetStringRange(entry.line)
                return range.length == 0 || (range.location >= 0 && range.location <= characters.length && range.length <= characters.length - range.location)
            }, .parameters)
        let key = unsafe Unmanaged.passUnretained(kCTFontAttributeName).toOpaque()
        let placed = lines.map { line, transform in
            let runs = CTLineGetGlyphRuns(line) as? [CTRun] ?? []
            let glyphs = runs.map { ($0, CTRunGetGlyphCount($0)) }.filter { $0.1 > 0 }.flatMap { run, count -> [(run: CTRun, range: CFRange, path: CGPath?, index: Int?)] in
                let font = unsafe CFDictionaryGetValue(CTRunGetAttributes(run), key).map { unsafe Unmanaged<CTFont>.fromOpaque($0).takeUnretainedValue() }
                let outlineFont = font.flatMap { CTFontGetSymbolicTraits($0).contains(.traitColorGlyphs) ? nil : $0 }
                let range = CFRange(location: 0, length: count)
                var glyphs = [CGGlyph](repeating: 0, count: count)
                var positions = Array(repeating: CGPoint.zero, count: count)
                var indices = Array(repeating: kCFNotFound, count: count)
                unsafe CTRunGetGlyphs(run, range, &glyphs)
                unsafe CTRunGetPositions(run, range, &positions)
                unsafe CTRunGetStringIndices(run, range, &indices)
                let matrix = CTRunGetTextMatrix(run)
                return indices.indices.compactMap { offset in
                    let index = indices[offset]
                    let character = (0..<characters.length).contains(index) ? characters.rangeOfComposedCharacterSequence(at: index) : nil
                    switch character {
                    case let character? where characters.substring(with: character).allSatisfy(\.isNewline): return nil
                    default:
                        let position = positions[offset]
                        var placement = CGAffineTransform(a: matrix.a, b: matrix.b, c: matrix.c, d: matrix.d, tx: position.x, ty: position.y)
                        let path = outlineFont.flatMap { unsafe CTFontCreatePathForGlyph($0, glyphs[offset], &placement) }.flatMap { $0.isEmpty ? nil : $0 }
                        return (run, CFRange(location: offset, length: 1), path, character?.location)
                    }
                }
            }
            return (glyphs: glyphs, transform: transform)
        }
        let ranks = ranks(placed.lazy.flatMap { $0.glyphs.lazy.compactMap(\.index).map { $0...$0 } })
        let workingSpace = rasterColorSpace ?? CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        let ink = workingSpace.flatMap { unsafe CGColor(colorSpace: $0, components: [CGFloat(color.x), CGFloat(color.y), CGFloat(color.z), 1]) }
        return try placed.map { entry throws(RenderingError) in
            try entry.glyphs.chunked(on: \.index).map { index, glyphs throws(RenderingError) -> Shaped? in
                let paths = glyphs.compactMap(\.path)
                let raster = glyphs.filter { $0.path == nil }.map { glyph in (run: glyph.run, range: glyph.range, bounds: CTRunGetImageBounds(glyph.run, nil, glyph.range)) }.filter { glyph in
                    !glyph.bounds.isEmpty
                }
                let rank = index.flatMap { ranks[$0] }
                switch (raster.isEmpty, paths.first) {
                case (true, nil): return nil
                case (true, let first?):
                    let path = paths.dropFirst().reduce(first) { partial, next in partial.union(next) }
                    return Shaped(shape: .outline(GlyphOutline(path: path)), transform: entry.transform, rank: rank)
                default:
                    let bounds = chain(paths.lazy.map(\.boundingBoxOfPath), raster.lazy.map(\.bounds)).reduce(CGRect.null) { partial, next in partial.union(next) }
                    let bitmap = try bitmap(in: bounds, scale: rasterScale, space: workingSpace) { context in
                        switch ink {
                        case let ink?: context.setFillColor(ink)
                        case nil: break
                        }
                        paths.forEach { path in
                            context.addPath(path)
                            context.fillPath()
                        }
                        raster.forEach { run, range, _ in
                            context.textPosition = .zero
                            CTRunDraw(run, context, range)
                        }
                    }
                    return Shaped(shape: .bitmap(bitmap), transform: entry.transform, rank: rank)
                }
            }.compactMap(\.self)
        }.flatMap(\.self)
    }

    private static func bitmap(in bounds: CGRect, scale: CGFloat, space: CGColorSpace?, draw: (CGContext) -> Void) throws(RenderingError) -> Bitmap {
        let area = bounds.applying(CGAffineTransform(scaleX: scale, y: scale)).integral.insetBy(dx: -1, dy: -1)
        let stride = MemoryLayout<SIMD4<Float16>>.stride
        switch (UInt32(exactly: area.width), UInt32(exactly: area.height), space) {
        case (let width?, let height?, let space?) where width > 0 && height > 0 && width <= UInt32.max / height:
            let format = CGBitmapInfo(alpha: .premultipliedLast, component: .float, byteOrder: .order16Little)
            switch unsafe CGContext(
                data: nil, width: Int(width), height: Int(height), bitsPerComponent: MemoryLayout<Float16>.size * UInt8.bitWidth, bytesPerRow: Int(width) * stride, space: space, bitmapInfo: format)
            {
            case let context?:
                context.clear(CGRect(x: 0, y: 0, width: Int(width), height: Int(height)))
                context.translateBy(x: -area.minX, y: -area.minY)
                context.scaleBy(x: scale, y: scale)
                draw(context)
                switch unsafe context.data {
                case let data?:
                    let pixels = unsafe Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: SIMD4<Float16>.self), count: Int(width) * Int(height)))
                    let local = SIMD4(Float(area.minX / scale), Float(area.minY / scale), Float(area.width / scale), Float(area.height / scale))
                    return Bitmap(bounds: local, size: SIMD2(width, height), pixels: pixels)
                case nil: throw .unavailable(.bitmapContext(width: Int(width), height: Int(height)))
                }
            case nil: throw .unavailable(.bitmapContext(width: Int(width), height: Int(height)))
            }
        default: throw .unmet(.parameters)
        }
    }
}
