internal import Algorithms
public import CoreGraphics
public import CoreText
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
internal import ShadingLayout
internal import SwiftUI
public import simd

// --- [TYPES] ---------------------------------------------------------------------------

public struct GlyphOutline: Sendable {
    internal let curves: [shader_glyph_curve]
    internal let bounds: SIMD4<Float>

    public init(contours: [[VectorSegment]], cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        let tolerance = cubicTolerance.isFinite && cubicTolerance > 0 ? cubicTolerance : 0.001
        let cosine = cornerCosine.isFinite ? min(max(cornerCosine, -1), 1) : 0.85
        let drawn = contours.map { Self.prepared($0, tolerance: tolerance, cornerCosine: cosine) }
        let area = drawn.joined().reduce(Float.zero) { sum, edge in sum + 2 * simd_cross(edge.p0, edge.p1).z + 2 * simd_cross(edge.p1, edge.p2).z + simd_cross(edge.p0, edge.p2).z }
        let oriented = drawn.flatMap { pieces in
            let contour = area < 0 ? pieces.reversed().map { (p0: $0.p2, p1: $0.p1, p2: $0.p0, channels: $0.channels) } : pieces
            return chain(contour, contour.prefix(1)).adjacentPairs().map { edge, next in
                shader_glyph_curve(start: edge.p0, control: edge.p1, end: edge.p2, following: Self.tangent(next.p0, next.p1, next.p2), channels: edge.channels)
            }
        }
        curves = oriented.sorted { first, second in min(first.start.x, first.end.x) < min(second.start.x, second.end.x) }
        let lower = curves.reduce(SIMD2<Float>(repeating: .infinity)) { minimum, curve in simd_min(minimum, simd_min(curve.start, curve.end)) }
        let upper = curves.reduce(SIMD2<Float>(repeating: -.infinity)) { maximum, curve in simd_max(maximum, simd_max(curve.start, curve.end)) }
        bounds = curves.isEmpty ? .zero : SIMD4(lower.x, lower.y, upper.x - lower.x, upper.y - lower.y)
    }

    private static func closed(_ contour: [VectorSegment], tolerance: Float) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>, source: Int)] {
        func finite(_ point: SIMD2<Float>) -> Bool { point.x.isFinite && point.y.isFinite }
        let pieces = contour.enumerated().flatMap { source, segment -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>, source: Int)] in
            switch segment {
            case .line(let start, let end): [(start, start * 0.5 + end * 0.5, end, source)]
            case .quadratic(let start, let control, let end): [(start, control, end, source)]
            case .cubic(let start, let first, let second, let end) where [start, first, second, end].allSatisfy(finite):
                VectorGeometry.quadratics(start, first, second, end, tolerance: tolerance, depth: 12).map { ($0.p0, $0.p1, $0.p2, source) }
            case .cubic: []
            }
        }
        let edges = pieces.filter { edge in (edge.p0 != edge.p2 || edge.p0 != edge.p1) && finite(edge.p0) && finite(edge.p1) && finite(edge.p2) }
        switch (edges.first, edges.last) {
        case (let first?, let last?) where last.p2 != first.p0:
            let middle = last.p2 * 0.5 + first.p0 * 0.5
            return edges + [(p0: last.p2, p1: middle, p2: first.p0, source: contour.count)]
        default: return edges
        }
    }

    public init(font: CTFont, glyph: CGGlyph, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(path: CTFontCreatePathForGlyph(font, glyph, nil), cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    fileprivate init(path: CGPath?, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(contours: path.map { VectorSegment.contours(of: $0.normalized(using: .winding)) } ?? [], cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    private static func tangent(_ start: SIMD2<Float>, _ control: SIMD2<Float>, _ end: SIMD2<Float>) -> SIMD2<Float> { (start == control ? end : control) - start }

    private static func prepared(_ contour: [VectorSegment], tolerance: Float, cornerCosine: Float) -> [(p0: SIMD2<Float>, p1: SIMD2<Float>, p2: SIMD2<Float>, channels: UInt32)] {
        let edges = closed(contour, tolerance: tolerance)
        let corners = chain(edges, edges.prefix(1)).adjacentPairs().map { prior, next in
            let incoming = -tangent(prior.p2, prior.p1, prior.p0)
            let outgoing = tangent(next.p0, next.p1, next.p2)
            return prior.source != next.source && simd_dot(incoming, outgoing) < cornerCosine * simd_length(incoming) * simd_length(outgoing)
        }
        let (red, green, blue): (UInt32, UInt32, UInt32) = (1, 1 << 1, 1 << 2)
        let pairs = [red | green, green | blue, blue | red]
        let count = corners.count(where: { $0 })
        let seam =
            switch count {
            case 0, 1: red | green | blue
            case _ where (count - 1).isMultiple(of: pairs.count): pairs[1]
            default: pairs[(count - 1) % pairs.count]
            }
        let channels = [seam] + pairs.cycled().prefix(max(0, count - 1)) + [seam]
        let runs = edges.indices.lazy.chunked { index, _ in !corners[index] }
        return zip(runs, channels).flatMap { run, channel in
            run.flatMap { index in
                let edge = edges[index]
                return VectorGeometry.splitQuadraticMonotonic(edge.p0, edge.p1, edge.p2).map { ($0.p0, $0.p1, $0.p2, channel) }
            }
        }
    }
}

@MemberwiseInit(.private) public struct GlyphAtlas: Sendable {
    public let texture: any MTLTexture
    public let tile: SIMD2<Int>
    public let columns: Int
    public let glyphCount: Int
    public let distanceRange: Float

    public static func build(_ outlines: [GlyphOutline], tile: SIMD2<UInt16>, columns: UInt16, distanceRange: Float, on device: any MTLDevice) throws(RenderingError) -> (atlas: Self, pass: Pass) {
        let pad = ceil(distanceRange) + 1
        try RenderingError.require(!outlines.isEmpty && columns > 0 && distanceRange.isFinite && distanceRange > 0 && Float(min(tile.x, tile.y)) > 2 * pad, .parameters)
        let wide = min(Int(columns), outlines.count)
        let high = (outlines.count - 1) / wide + 1
        try RenderingError.require(high <= Int(Int32.max) / Int(tile.y), .capacity(high, limit: Int(Int32.max) / Int(tile.y)))
        let bounds = SIMD2(Int(tile.x), Int(tile.y))
        let curves = outlines.map(\.curves)
        let longest = curves.lazy.map(\.count).max() ?? 0
        let limit = min(Int(shader_most_atlas_curves), (1 << 30) / (outlines.count * bounds.x * bounds.y))
        try RenderingError.require(longest <= limit, .capacity(longest, limit: limit))
        let spans = try RasterVisualization.spans(curves)
        let texture = try RasterVisualization.scratch(on: device, .rgba16Float, width: wide * bounds.x, height: high * bounds.y, label: "GlyphAtlas")
        let size = SIMD2<Float>(tile)
        let interior = size - 2 * pad
        let maps = outlines.map { outline -> shader_glyph_placement in
            let extent = simd_max(outline.bounds.highHalf, SIMD2<Float>(repeating: 1e-6))
            let by = interior / extent
            let scale = min(by.x, by.y)
            let origin = (size - extent * scale) * 0.5 - outline.bounds.lowHalf * scale
            return shader_glyph_placement(origin: origin, scale: scale)
        }
        let pass = EffectLibrary.pass(
            "glyph_atlas", textures: [texture],
            buffers: [
                .buffer(try device.buffer(copying: curves.flatMap(\.self).span, label: "GlyphOutline")), .buffer(try device.buffer(copying: spans.span, label: "GlyphRanges")),
                .buffer(try device.buffer(copying: maps.span, label: "GlyphMaps")), .value(shader_glyph_atlas(tile: SIMD2(UInt32(tile.x), UInt32(tile.y)), columns: UInt32(wide), reach: distanceRange))
            ], grid: .threads(RasterVisualization.grid(bounds.x, bounds.y, outlines.count)))
        return (Self(texture: texture, tile: bounds, columns: wide, glyphCount: outlines.count, distanceRange: distanceRange), pass)
    }

    public func render(glyph index: Int, into target: any MTLTexture, style: GlyphFieldStyle) throws(RenderingError) -> Pass {
        try RenderingError.require((0..<glyphCount).contains(index), .parameters)
        let crop = SIMD4(Float((index % columns) * tile.x), Float((index / columns) * tile.y), Float(tile.x), Float(tile.y))
        let (look, record, items) = try style.uniforms(crop: crop, reach: distanceRange)
        return EffectLibrary.pass(
            "glyph_shade", textures: [target, texture], buffers: [record, .buffer(try target.device.buffer(copying: items.span, label: "GlyphStyleItems"))], constants: [1: .uint32(look.rawValue)])
    }
}

public enum GlyphFieldStyle: Sendable {
    @MemberwiseInit(.public) public struct NeonResponse: Equatable, Sendable {
        public var coreGain: Float = 1.35
        public var gasGain: Float = 1.15
        public var bloomGain: Float = 0.72
        public var bloomAtBreak: Float = 0.55
        public var gasFalloff: Float = 2
        public var gasOpacity: Float = 0.85
        public var luminousOpacity: Float = 1.15
        public var haloShoulder: Float = 0.8
    }

    @MemberwiseInit(.public) public struct InkResponse: Equatable, Sendable {
        public var settledDeposit: Float = 0.65
        public var paperGrain: Float = 0.35
        public var centerDepletion: Float = 0.2
        public var bleedShare: Float = 0.45
    }

    public struct TubeBreak: Sendable {
        public let center: SIMD2<Float>
        public let radius: Float

        public init(normalizedCenter: SIMD2<Float>, radius: Float) {
            center = normalizedCenter
            self.radius = max(radius, 0)
        }
    }

    case finish(
        fill: SIMD4<Float>, weight: Float = 0, outline: SIMD4<Float> = .zero, outlineWidth: Float = 0, glow: SIMD4<Float> = .zero, glowRadius: Float = 0, shadow: SIMD4<Float> = .zero,
        shadowOffset: SIMD2<Float> = .zero, shadowFeather: Float = 0, bevel: Float = 0, relief: Float = 0, light: SIMD2<Float> = SIMD2(0, -1), lighting: MaterialLighting? = nil, profile: [Float] = [])
    case extrude(
        face: SIMD4<Float>, wall: SIMD4<Float>, displacement: SIMD2<Float>, bevel: Float, light: SIMD2<Float>, relief: Float = 0.5, steps: UInt16 = 64, lighting: MaterialLighting? = nil,
        profile: [Float] = [])
    case neon(
        core: SIMD4<Float>, gas: SIMD4<Float>, bloom: SIMD4<Float>, wall: SIMD4<Float>, radius: Float, bloomRadius: Float, wallRadius: Float, wallOffset: SIMD2<Float>, power: Float,
        flicker: Float = 0, time: Float = 0, seed: UInt32 = 0, breaks: [TubeBreak] = [], coreShare: Float = 0.65, haloFalloff: Float = 3, flickerRate: Float = 24, wallLight: Float = 0.4675,
        response: NeonResponse = NeonResponse())
    case ink(
        tint: SIMD4<Float>, spread: Float, strokeWidth: Float, fiberScale: Float, fiberStretch: SIMD2<Float> = SIMD2(1, 3), density: Float = 0.85, paperHeight: Float = 0.5, seed: UInt32 = 0,
        response: InkResponse = InkResponse())

    private static func solid(lighting: MaterialLighting?, light: SIMD2<Float>, profile: [Float]) throws(RenderingError) -> (room: shader_illumination, items: Data) {
        try RenderingError.require(profile.count <= Int(shader_most_bevel_heights), .capacity(profile.count, limit: Int(shader_most_bevel_heights)))
        try RenderingError.require(profile.allSatisfy(\.isFinite), .parameters)
        let key = MaterialLighting.Light.key
        let lamp = MaterialLighting.Light(direction: SIMD3(light.x, light.y, 1), intensity: key.intensity, angularRadius: key.angularRadius)
        let (room, lamps) = (lighting ?? MaterialLighting(lights: [lamp])).illumination(in: EffectContext())
        return (room, lamps + Data(elements: profile) + Data(elements: [Float.zero]))
    }

    fileprivate func uniforms(crop: SIMD4<Float>, reach: Float) throws(RenderingError) -> (look: shader_glyph_look, record: Pass.Argument, items: Data) {
        let extent = { (value: Float) in min(max(value, 0), reach) }
        let unit = RasterVisualization.unit
        var tile = shader_glyph_tile(crop: crop, weight: 0)
        switch self {
        case .finish(let fill, let weight, let outline, let stroke, let glow, let halo, let shadow, let offset, let feather, let bevel, let relief, let light, let lighting, let profile):
            let (room, items) = try Self.solid(lighting: lighting, light: light, profile: profile)
            tile.weight = min(max(weight, -reach), reach)
            var record = shader_glyph_solid()
            (record.face, record.outline, record.glow, record.shadow) = (fill, outline, glow, shadow)
            (record.shadow_offset, record.tile, record.room) = (offset, tile, room)
            record.halo = shader_glyph_halo(radius: extent(halo), falloff: 3, shoulder: 0.8)
            (record.outline_width, record.shadow_feather) = (extent(stroke), extent(feather))
            (record.bevel, record.height) = (extent(bevel), relief * extent(bevel))
            (record.refractive_index, record.steps, record.profile) = (1.5, 1, UInt32(profile.count))
            return (.solid, .value(record), items)
        case .extrude(let face, let wall, let distance, let bevel, let light, let relief, let steps, let lighting, let profile):
            try RenderingError.require(UInt32(steps) <= shader_most_extrusion_steps, .capacity(Int(steps), limit: Int(shader_most_extrusion_steps)))
            let (room, items) = try Self.solid(lighting: lighting, light: light, profile: profile)
            var record = shader_glyph_solid()
            (record.face, record.wall, record.extrusion) = (face, wall, distance)
            (record.tile, record.room, record.halo) = (tile, room, shader_glyph_halo(radius: 0, falloff: 3, shoulder: 0.8))
            (record.bevel, record.height) = (extent(bevel), relief * extent(bevel))
            (record.refractive_index, record.occlusion) = (1.5, 0.38)
            (record.steps, record.profile) = (UInt32(max(1, steps)), UInt32(profile.count))
            return (.solid, .value(record), items)
        case .neon(
            let core, let gas, let bloom, let wall, let radius, let halo, let wallRadius, let offset, let power, let flicker, let time, let seed, let breaks, let share, let falloff, let rate,
            let bounce, let response):
            let cuts = breaks.filter { gap in gap.center.x.isFinite && gap.center.y.isFinite && gap.radius.isFinite }.map { gap in
                shader_tube_break(center: gap.center, radius: gap.radius, reserved: 0)
            }
            try RenderingError.require(cuts.count <= Int(shader_most_tube_breaks), .capacity(cuts.count, limit: Int(shader_most_tube_breaks)))
            let turns = Double(time) * Double(max(0, rate))
            let period = Double(Int(UInt16.max) + 1)
            let (fall, shoulder) = (falloff.isFinite ? max(0, falloff) : 0, unit(response.haloShoulder))
            var record = shader_glyph_neon()
            (record.core, record.gas, record.bloom, record.wall) = (core, gas, bloom, wall)
            (record.wall_offset, record.tile) = (offset, tile)
            record.bloom_halo = shader_glyph_halo(radius: extent(halo), falloff: fall, shoulder: shoulder)
            record.wall_halo = shader_glyph_halo(radius: extent(wallRadius), falloff: fall, shoulder: shoulder)
            (record.radius, record.power, record.flicker) = (extent(radius), max(0, power), unit(flicker))
            record.turns = turns.isFinite ? Float(turns.truncatingRemainder(dividingBy: period)) : 0
            (record.core_share, record.core_gain) = (unit(share), max(0, response.coreGain))
            (record.gas_gain, record.gas_falloff, record.gas_opacity) = (max(0, response.gasGain), max(0, response.gasFalloff), unit(response.gasOpacity))
            (record.bloom_gain, record.bloom_at_break) = (max(0, response.bloomGain), unit(response.bloomAtBreak))
            (record.wall_light, record.luminous_opacity) = (unit(bounce), max(0, response.luminousOpacity))
            (record.breaks, record.seed) = (UInt32(cuts.count), seed)
            return (.neon, .value(record), Data(elements: cuts))
        case .ink(let tint, let spread, let stroke, let scale, let stretch, let density, let paper, let seed, let response):
            var record = shader_glyph_ink()
            (record.color, record.fiber_stretch, record.tile) = (tint, stretch, tile)
            (record.fiber_scale, record.spread, record.stroke_width) = (max(0.125, scale), extent(spread), max(0, stroke))
            (record.bleed_share, record.density, record.paper_height) = (max(0, response.bleedShare), unit(density), unit(paper))
            (record.settled_deposit, record.paper_grain) = (unit(response.settledDeposit), max(0, response.paperGrain))
            (record.center_depletion, record.seed) = (max(0, response.centerDepletion), seed)
            return (.ink, .value(record), Data(elements: [UInt32.zero]))
        }
    }
}

public struct DryMedium: Sendable {
    public struct Substrate: Sendable {
        public let height: any MTLTexture
        public let pageBounds: CGRect
        public let heightRange: ClosedRange<Float>

        internal let page: Pass.Argument

        public init(height: any MTLTexture, heightRange: ClosedRange<Float>, pageBounds: CGRect? = nil) throws(RenderingError) {
            let bounds = pageBounds ?? CGRect(x: 0, y: 0, width: height.width, height: height.height)
            let page = try PlotRegion(minimum: SIMD2(Float(bounds.minX), Float(bounds.minY)), extent: SIMD2(Float(bounds.width), Float(bounds.height)))
            try RenderingError.require(!page.isEmpty, .parameters)
            try RenderingError.require(!height.pixelFormat.appliesSRGBTransfer, .pixelFormat(height.pixelFormat))
            self.height = height
            self.heightRange = heightRange
            self.pageBounds = bounds
            let (area, scale) = (page.packed, try heightRange.axis())
            self.page = .value(shader_dry_substrate(origin: area.lowHalf, size: area.highHalf, lowest: scale.x, span: scale.y))
        }
    }

    public let color: SIMD4<Float>
    public let grainSize: Float
    public let pressureCurve: Float
    public let tiltResponse: Float
    public let opacity: Float
    public let pageOrigin: SIMD2<Float>
    public let coarseGrain: Float
    public let softness: Float
    public let seed: UInt32

    public init(
        color: SIMD4<Float>, grainSize: Float, pressureCurve: Float, tiltResponse: Float, opacity: Float, pageOrigin: SIMD2<Float> = .zero, coarseGrain: Float = 0.5, softness: Float = 0.16,
        seed: UInt32 = 0
    ) {
        self.color = color
        self.grainSize = max(0.125, grainSize)
        self.pressureCurve = max(0.01, pressureCurve)
        self.tiltResponse = tiltResponse
        self.opacity = RasterVisualization.unit(opacity)
        self.pageOrigin = pageOrigin
        self.coarseGrain = RasterVisualization.unit(coarseGrain)
        self.softness = RasterVisualization.unit(softness)
        self.seed = seed
    }

    internal var uniforms: shader_dry_media {
        shader_dry_media(
            color: color, page_origin: pageOrigin, grain_size: grainSize, pressure_curve: pressureCurve, tilt_response: tiltResponse, opacity: opacity, coarse_grain: coarseGrain, softness: softness,
            grain_ratio: 2.73, tooth_grain: 0.125, seed: seed, reserved: 0)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

public enum GlyphVisualization: Sendable {
    struct Bitmap: Sendable {
        let bounds: SIMD4<Float>
        let size: SIMD2<UInt32>
        let pixels: [SIMD4<Float16>]
    }

    fileprivate enum Shape: Sendable {
        case outline(GlyphOutline)
        case bitmap(Bitmap)

        var bounds: SIMD4<Float> {
            switch self {
            case .outline(let outline): outline.bounds
            case .bitmap(let bitmap): bitmap.bounds
            }
        }
    }

    @MemberwiseInit(.fileprivate) public struct Instance: Sendable {
        @Init(label: "_") fileprivate let shape: Shape
        @Init(label: "clipTransform") public let transform: simd_float4x4
        public let color: SIMD4<Float>
        public let sourceIndex: Int?

        public init(_ outline: GlyphOutline, clipTransform: simd_float4x4, color: SIMD4<Float>, sourceIndex: Int = 0) {
            self.init(.outline(outline), clipTransform: clipTransform, color: color, sourceIndex: sourceIndex)
        }

        public var outline: GlyphOutline? {
            switch shape {
            case .outline(let outline): outline
            case .bitmap: nil
            }
        }

        var bitmap: Bitmap? {
            switch shape {
            case .outline: nil
            case .bitmap(let bitmap): bitmap
            }
        }
    }

    // --- [SHAPING]

    public static func instances(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil
    ) throws(RenderingError) -> [Instance] {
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
        let ranks = GlyphRevealEffect.ranks(placed.lazy.flatMap { $0.glyphs.lazy.compactMap(\.index).map { $0...$0 } })
        let workingSpace = rasterColorSpace ?? CGColorSpace(name: CGColorSpace.extendedLinearSRGB)
        let ink = workingSpace.flatMap { unsafe CGColor(colorSpace: $0, components: [CGFloat(color.x), CGFloat(color.y), CGFloat(color.z), 1]) }
        return try placed.map { entry throws(RenderingError) in
            try entry.glyphs.chunked(on: \.index).map { index, glyphs throws(RenderingError) -> Instance? in
                let paths = glyphs.compactMap(\.path)
                let raster = glyphs.filter { $0.path == nil }.map { glyph in (run: glyph.run, range: glyph.range, bounds: CTRunGetImageBounds(glyph.run, nil, glyph.range)) }.filter { glyph in
                    !glyph.bounds.isEmpty
                }
                let rank = index.flatMap { ranks[$0] }
                switch (raster.isEmpty, paths.first) {
                case (true, nil): return nil
                case (true, let first?):
                    let path = paths.dropFirst().reduce(first) { partial, next in partial.union(next) }
                    return Instance(.outline(GlyphOutline(path: path)), clipTransform: entry.transform, color: color, sourceIndex: rank)
                default:
                    let bounds = chain(paths.lazy.map(\.boundingBoxOfPath), raster.lazy.map(\.bounds)).reduce(CGRect.null) { partial, next in partial.union(next) }
                    let bitmap = try Self.bitmap(in: bounds, scale: rasterScale, space: workingSpace) { context in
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
                    return Instance(.bitmap(bitmap), clipTransform: entry.transform, color: color, sourceIndex: rank)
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

    // --- [DRAWING]

    public static func draw(
        _ instances: [Instance], into target: any MTLTexture, bands: UInt8? = nil, embolden: Float = 0, padding: Float = 1, reveal: GlyphRevealEffect? = nil, load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        let active = instances.compactMap { instance -> (Instance, Float)? in
            let phase = instance.sourceIndex.flatMap { reveal?.progress(at: $0) } ?? 1
            return phase > 0 && instance.outline?.curves.isEmpty != true ? (instance, phase) : nil
        }
        let outlined = active.map { $0.0.outline?.curves ?? [] }
        let ranges = try RasterVisualization.spans(outlined, limit: Int(shader_glyph_entry_continued))
        let bitmapOffsets = active.reductions(UInt64.zero) { offset, glyph in offset + UInt64(glyph.0.bitmap?.pixels.count ?? 0) }
        let bitmapLimit = min(Int(UInt32.max), target.device.maxBufferLength / MemoryLayout<SIMD4<Float16>>.stride)
        try RenderingError.require((bitmapOffsets.last ?? 0) <= UInt64(bitmapLimit), .capacity(Int(clamping: bitmapOffsets.last ?? 0), limit: bitmapLimit))
        let count = bands.map { max(1, Int($0)) } ?? min(max(1, (outlined.lazy.map(\.count).max() ?? 0) / 16), Int(shader_most_glyph_bands))
        let offset = max(1e-6, padding)
        let bold = RasterVisualization.unit(embolden)
        let (rise, blur, grain, softness) = (reveal?.profile ?? .fade).controls()
        let direction: SIMD2<Float> = reveal?.axis == .vertical ? SIMD2(1, 0) : SIMD2(0, -1)
        let pixel = 2 / RasterVisualization.extent(target)
        let clipStep = direction * pixel
        let corners = [SIMD2<Float>(0, 0), SIMD2(1, 0), SIMD2(0, 1), SIMD2(1, 1)]
        let extents = active.map { instance, phase in
            let bounds = instance.shape.bounds + SIMD4(-offset, -offset, 2 * offset, 2 * offset)
            let spread = blur * (1 - phase)
            switch spread {
            case _ where spread > 0 || bold > 0:
                let transform = instance.transform
                let project = simd_float3x3(
                    SIMD3(transform[0].x, transform[0].y, transform[0].w), SIMD3(transform[1].x, transform[1].y, transform[1].w), SIMD3(transform[3].x, transform[3].y, transform[3].w))
                let unproject = project.inverse
                let reach = simd_abs(direction) * spread + bold
                let shifts = corners.map { corner in SIMD3((2 * corner - 1) * reach * pixel, 0) }
                let displaced = corners.flatMap { corner -> [SIMD2<Float>] in
                    let point = bounds.lowHalf + bounds.highHalf * corner
                    let clip = project * SIMD3(point.x, point.y, 1)
                    return shifts.map { shift in
                        let local = unproject * (clip + clip.z * shift)
                        return SIMD2(local.x, local.y) / local.z
                    }
                }
                let lower = displaced.reduce(bounds.lowHalf, simd_min)
                let upper = displaced.reduce(bounds.lowHalf + bounds.highHalf, simd_max)
                return SIMD4(lower.x, lower.y, upper.x - lower.x, upper.y - lower.y)
            default: return bounds
            }
        }
        try RenderingError.require(extents.allSatisfy { extent in extent.indices.allSatisfy { extent[$0].isFinite } && extent.z > 0 && extent.w > 0 }, .parameters)
        let placement = zip(zip(active, extents), bitmapOffsets).map { placed, offset -> shader_glyph_instance in
            let ((instance, phase), extent) = placed
            let axes = instance.transform.columns
            var record = shader_glyph_instance()
            record.transform = metal_packed_float4x4(rows: (axes.0, axes.1, axes.2, axes.3))
            (record.color, record.extent, record.picture) = (instance.color, extent, instance.bitmap?.bounds ?? .zero)
            (record.texels, record.first_texel) = (instance.bitmap?.size ?? .zero, UInt32(offset))
            (record.phase, record.rise, record.blur) = (phase, (1 - phase) * rise, (1 - phase) * blur)
            record.grain = grain
            return record
        }
        let rows = zip(zip(outlined, extents), ranges).map { glyph, span -> [[UInt32]] in
            let (curves, extent) = glyph
            let height = extent.w / Float(count)
            return (0..<count).map { band -> [UInt32] in
                let low = extent.y + Float(band) * height
                let high = extent.y + Float(band + 1) * height
                return curves.enumerated().compactMap { index, curve -> UInt32? in
                    let (bottom, top) = (min(curve.start.y, curve.end.y), max(curve.start.y, curve.end.y))
                    let continued = band > 0 && bottom <= low ? shader_glyph_entry_continued : 0
                    return top >= low && bottom <= high ? (span.x + UInt32(index)) | continued : nil
                }
            }
        }
        let most = rows.lazy.map { glyph in glyph.reduce(0) { sum, row in sum + row.count } }.max() ?? 0
        try RenderingError.require(most <= Int(shader_most_glyph_entries), .capacity(most, limit: Int(shader_most_glyph_entries)))
        switch placement.count {
        case 0: return .render(into: target, load: load)
        case let copies:
            let entries = rows.flatMap(\.self)
            let spans = try RasterVisualization.spans(entries)
            let device = target.device
            let arguments = Pass.bindings(buffers: [
                .buffer(try device.buffer(copying: placement.span, label: "GlyphInstances")), .buffer(try device.buffer(copying: outlined.flatMap(\.self).span, label: "GlyphCurves")),
                .buffer(try device.buffer(copying: spans.span, label: "GlyphBands")), .buffer(try device.buffer(copying: entries.flatMap(\.self).span, label: "GlyphBandEntries")),
                .value(shader_glyph_drawing(step: clipStep, embolden: bold, softness: softness, bands: UInt32(count), reserved: 0)),
                .buffer(try device.buffer(copying: active.flatMap { $0.0.bitmap?.pixels ?? [] }.span, label: "GlyphBitmapPixels"))
            ])
            return Pass.render(into: target, load: load) {
                .draw(
                    .functions(vertex: "glyph_vertex", fragment: "glyph_fragment", library: .bundle(EffectLibrary.bundle), blendModes: [.premultipliedAlpha]),
                    .primitives(.triangleStrip, vertexCount: 4, instances: copies), sharedBindings: arguments)
            }
        }
    }

    public static func dryMedia(_ stroke: any MTLTexture, into target: any MTLTexture, medium: DryMedium, substrate: DryMedium.Substrate? = nil) throws(RenderingError) -> Pass {
        let inputs = [stroke, substrate?.height].compactMap(\.self)
        let buffers: [Pass.Argument] = [.value(medium.uniforms)] + (substrate.map { [$0.page] } ?? [])
        return EffectLibrary.pass("dry_media", textures: [target] + inputs, buffers: buffers, constants: [0: .bool(substrate != nil)])
    }
}
