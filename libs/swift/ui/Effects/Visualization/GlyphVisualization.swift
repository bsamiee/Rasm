public import CoreGraphics
public import CoreText
public import Encoding
@unsafe @preconcurrency public import Metal
public import Rendering
public import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct GlyphOutline: Sendable {
    internal struct Curve: Sendable {
        let start: SIMD2<Float>
        let control: SIMD2<Float>
        let end: SIMD2<Float>
        let channel: UInt32

        var uniforms: [SIMD4<Float>] { [SIMD4(start.x, start.y, end.x, end.y), SIMD4(control.x, control.y, Float(bitPattern: channel), 0)] }
    }

    internal struct RenderCurve: Sendable {
        let start: SIMD2<Float>
        let control: SIMD2<Float>
        let cubic: SIMD2<Float>?
        let end: SIMD2<Float>

        var minimum: SIMD2<Float> { simd_min(start, simd_min(control, simd_min(cubic ?? control, end))) }
        var maximum: SIMD2<Float> { simd_max(start, simd_max(control, simd_max(cubic ?? control, end))) }

        var uniforms: [SIMD4<Float>] {
            let second = cubic ?? SIMD2<Float>(repeating: .nan)
            return [SIMD4(start.x, start.y, end.x, end.y), SIMD4(control.x, control.y, second.x, second.y)]
        }

        var isFinite: Bool { [start, control, cubic ?? control, end].allSatisfy { point in point.x.isFinite && point.y.isFinite } }
    }

    internal let renderCurves: [RenderCurve]
    internal let curves: [Curve]
    internal let bounds: SIMD4<Float>

    public init(contours: [[VectorSegment]], cubicTolerance: Float = 0.001) {
        let tolerance = cubicTolerance.isFinite && cubicTolerance > 0 ? cubicTolerance : 0.001
        let maximumResidualSquared = 108 * tolerance * tolerance
        let curves = contours.flatMap { contour -> [Curve] in
            let edges = contour.flatMap { segment -> [(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)] in
                switch segment {
                case .line(let start, let end): [(start, (start + end) * 0.5, end)]
                case .quadratic(let start, let control, let end): [(start, control, end)]
                case .cubic(let a, let b, let c, let d): Self.quadratics(a, b, c, d, maximumResidualSquared: maximumResidualSquared, attempts: 12)
                }
            }.filter { start, control, end in [start, control, end].allSatisfy { point in point.x.isFinite && point.y.isFinite } && (start != end || start != control) }
            let corners = zip(edges, edges.dropFirst() + edges.prefix(1)).map { prior, next in
                let incoming = prior.2 - prior.1
                let outgoing = next.1 - next.0
                return simd_dot(incoming, outgoing) < 0.85 * simd_length(incoming) * simd_length(outgoing)
            }
            let loop = zip(edges, corners)
            let seam = corners.firstIndex(of: true).map { $0 + 1 } ?? 0
            let coloring = Array(loop.dropFirst(seam)) + Array(loop.prefix(seam))
            let cornerCount = corners.count(where: { $0 })
            let afterCorners = coloring.reduce(into: (edgeCount: 0, pieces: [Curve]())) { result, entry in
                let (edge, corner) = entry
                let lane = result.edgeCount % 3
                let final = result.edgeCount == cornerCount - 1 && lane == 0
                let channel: UInt32 = cornerCount < 2 ? 7 : [3, 6, 5][final ? 1 : lane]
                result.pieces.append(
                    contentsOf: VectorGeometry.splitQuadraticMonotonic(edge.0, edge.1, edge.2).map { piece in Curve(start: piece.p0, control: piece.p1, end: piece.p2, channel: channel) })
                result.edgeCount += corner ? 1 : 0
            }
            return afterCorners.pieces
        }
        self.curves = curves
        let renderCurves = contours.flatMap { contour in
            contour.map { segment -> RenderCurve in
                switch segment {
                case .line(let start, let end): RenderCurve(start: start, control: (start + end) * 0.5, cubic: nil, end: end)
                case .quadratic(let start, let control, let end): RenderCurve(start: start, control: control, cubic: nil, end: end)
                case .cubic(let start, let first, let second, let end): RenderCurve(start: start, control: first, cubic: second, end: end)
                }
            }
        }.filter(\.isFinite)
        self.renderCurves = renderCurves
        let lower = renderCurves.map(\.minimum).reduce(SIMD2<Float>(repeating: .infinity), simd_min)
        let upper = renderCurves.map(\.maximum).reduce(SIMD2<Float>(repeating: -.infinity), simd_max)
        bounds = renderCurves.isEmpty ? .zero : SIMD4(lower.x, lower.y, upper.x - lower.x, upper.y - lower.y)
    }

    public init(font: CTFont, glyph: CGGlyph, cubicTolerance: Float = 0.001) {
        var contours: [[VectorSegment]] = []
        var contour: [VectorSegment] = []
        var previous = SIMD2<Float>.zero
        var start = SIMD2<Float>.zero
        unsafe CTFontCreatePathForGlyph(font, glyph, nil)?.applyWithBlock { pointer in
            let element = unsafe pointer.pointee
            let point: (Int) -> SIMD2<Float> = { index in
                let p = unsafe element.points[index]
                return SIMD2(Float(p.x), Float(p.y))
            }
            switch unsafe element.type {
            case .moveToPoint:
                contours.append(contour)
                contour = []
                previous = point(0)
                start = previous
            case .addLineToPoint:
                let end = point(0)
                contour.append(.line(previous, end))
                previous = end
            case .addQuadCurveToPoint:
                let end = point(1)
                contour.append(.quadratic(previous, point(0), end))
                previous = end
            case .addCurveToPoint:
                let end = point(2)
                contour.append(.cubic(previous, point(0), point(1), end))
                previous = end
            case .closeSubpath:
                contour.append(.line(previous, start))
                contours.append(contour)
                contour = []
                previous = start
            @unknown default: ()
            }
        }
        self.init(contours: contours + [contour], cubicTolerance: cubicTolerance)
    }

    // --- [CURVES]

    private static func quadratics(
        _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>, maximumResidualSquared: Float, attempts: Int
    ) -> [(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)] {
        let difference = d - 3 * c + 3 * b - a
        return switch (attempts, simd_length_squared(difference)) {
        case (0, _), (_, ...maximumResidualSquared): [(a, (3 * (b + c) - a - d) * 0.25, d)]
        default: subdivided(a, b, c, d, maximumResidualSquared: maximumResidualSquared, attempts: attempts - 1)
        }
    }

    private static func subdivided(
        _ a: SIMD2<Float>, _ b: SIMD2<Float>, _ c: SIMD2<Float>, _ d: SIMD2<Float>, maximumResidualSquared: Float, attempts: Int
    ) -> [(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)] {
        let ab = (a + b) * 0.5
        let bc = (b + c) * 0.5
        let cd = (c + d) * 0.5
        let p = (ab + bc) * 0.5
        let q = (bc + cd) * 0.5
        let middle = (p + q) * 0.5
        return quadratics(a, ab, p, middle, maximumResidualSquared: maximumResidualSquared, attempts: attempts)
            + quadratics(middle, q, cd, d, maximumResidualSquared: maximumResidualSquared, attempts: attempts)
    }
}

public struct GlyphAtlas: Sendable {
    public let texture: any MTLTexture
    public let tile: SIMD2<Int>
    public let columns: Int
    public let glyphCount: Int
    public let distanceRange: Float

    private init(texture: any MTLTexture, tile: SIMD2<Int>, columns: Int, glyphCount: Int, distanceRange: Float) {
        self.texture = texture
        self.tile = tile
        self.columns = columns
        self.glyphCount = glyphCount
        self.distanceRange = distanceRange
    }

    public static func build(
        _ outlines: [GlyphOutline], tile: SIMD2<UInt16>, columns: UInt16, distanceRange: Float, on device: any MTLDevice
    ) throws(DomainError<MetalPipelineReason>) -> (atlas: Self, pass: Pass) {
        let pad = ceil(distanceRange) + 1
        try VisualizationStorage.require(
            !outlines.isEmpty && columns > 0 && distanceRange.isFinite && distanceRange > 0 && Float(min(tile.x, tile.y)) > 2 * pad, "Glyph atlas cells need positive interior and distance padding")
        let wide = min(Int(columns), outlines.count)
        let high = (outlines.count - 1) / wide + 1
        try VisualizationStorage.require(high <= Int(Int32.max) / Int(tile.y), "Glyph atlas extent exceeds the GPU texture range")
        let bounds = SIMD2(Int(tile.x), Int(tile.y))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: wide * bounds.x, height: high * bounds.y, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let texture = try VisualizationStorage.texture(descriptor, on: device, label: "GlyphAtlas")
        let payload = try GlyphVisualization.geometry(outlines)
        let maps = outlines.map { outline -> SIMD4<Float> in
            let extent = simd_max(outline.bounds.highHalf, SIMD2<Float>(repeating: 1e-6))
            let interior = SIMD2(Float(tile.x), Float(tile.y)) - 2 * pad
            let by = interior / extent
            let scale = min(by.x, by.y)
            let origin = (SIMD2(Float(tile.x), Float(tile.y)) - extent * scale) * 0.5 - outline.bounds.lowHalf * scale
            return SIMD4(origin.x, origin.y, scale, 0)
        }
        let pass = Pass(
            "glyph_atlas",
            [
                "curves": .buffer(try VisualizationStorage.shared(payload.curves, on: device, label: "GlyphOutline")),
                "spans": .buffer(try VisualizationStorage.shared(payload.spans, on: device, label: "GlyphRanges")),
                "mappings": .buffer(try VisualizationStorage.shared(maps, on: device, label: "GlyphMaps")), "layout": .value(SIMD4(UInt32(wide), UInt32(tile.x), UInt32(tile.y), 0)),
                "reach": .value(distanceRange), "output": .texture(texture)
            ], grid: .threads(VisualizationStorage.grid(bounds.x, bounds.y, outlines.count)))
        return (Self(texture: texture, tile: bounds, columns: wide, glyphCount: outlines.count, distanceRange: distanceRange), pass)
    }

    public func render(glyph index: Int, into target: any MTLTexture, style: GlyphFieldStyle) throws(DomainError<MetalPipelineReason>) -> Pass {
        try VisualizationStorage.check(target, reading: [texture])
        try VisualizationStorage.require((0..<glyphCount).contains(index), "The selected glyph is outside the atlas")
        let crop = SIMD4(Float((index % columns) * tile.x), Float((index / columns) * tile.y), Float(tile.x), Float(tile.y))
        let (kind, seed, controls) = style.uniforms(reach: distanceRange)
        let cuts = style.cuts
        try VisualizationStorage.require(cuts.count <= Int(UInt32.max), "The neon stop table exceeds the GPU index range")
        return Pass(
            "glyph_shade",
            [
                "output": .texture(target), "field": .texture(texture), "uniforms": .buffer(try VisualizationStorage.shared([crop] + controls + cuts, on: target.device, label: "GlyphStyle")),
                "kind_seed": .value(SIMD4(kind, seed, UInt32(cuts.count), 0))
            ], grid: .threads(VisualizationStorage.grid(target)))
    }
}

public enum GlyphFieldStyle: Sendable {
    public struct TubeBreak: Sendable {
        public let center: SIMD2<Float>
        public let radius: Float

        public init(normalizedCenter: SIMD2<Float>, radius: Float) {
            precondition(normalizedCenter.x.isFinite && normalizedCenter.y.isFinite && radius.isFinite && radius >= 0)
            center = normalizedCenter
            self.radius = radius
        }
    }

    case finish(
        fill: SIMD4<Float>, weight: Float = 0, outline: SIMD4<Float> = .zero, outlineWidth: Float = 0, glow: SIMD4<Float> = .zero, glowRadius: Float = 0, shadow: SIMD4<Float> = .zero,
        shadowOffset: SIMD2<Float> = .zero, shadowFeather: Float = 0, bevel: Float = 0, relief: Float = 0, light: SIMD2<Float> = SIMD2(0, -1))
    case extrude(face: SIMD4<Float>, wall: SIMD4<Float>, displacement: SIMD2<Float>, bevel: Float, light: SIMD2<Float>, relief: Float = 0.5, steps: UInt16 = 64)
    case neon(
        core: SIMD4<Float>, gas: SIMD4<Float>, bloom: SIMD4<Float>, wall: SIMD4<Float>, radius: Float, bloomRadius: Float, wallRadius: Float, wallOffset: SIMD2<Float>, power: Float,
        flicker: Float = 0, time: Float = 0, seed: UInt32 = 0, breaks: [TubeBreak] = [])
    case ink(tint: SIMD4<Float>, spread: Float, strokeWidth: Float, fiberScale: Float, fiberStretch: SIMD2<Float> = SIMD2(1, 3), density: Float = 0.85, paperHeight: Float = 0.5, seed: UInt32 = 0)

    fileprivate var cuts: [SIMD4<Float>] {
        switch self {
        case .neon(_, _, _, _, _, _, _, _, _, _, _, _, let breaks): breaks.map { gap in SIMD4(gap.center.x, gap.center.y, gap.radius, 0) }
        case .finish, .extrude, .ink: []
        }
    }

    fileprivate func uniforms(reach: Float) -> (UInt32, UInt32, [SIMD4<Float>]) {
        let extent = { (value: Float) in min(max(value, 0), reach) }
        switch self {
        case .finish(let fill, let weight, let outline, let stroke, let glow, let halo, let shadow, let offset, let feather, let bevel, let relief, let light):
            return (
                0, 0,
                [
                    SIMD4(min(max(weight, -reach), reach), extent(stroke), extent(halo), extent(feather)), SIMD4(offset.x, offset.y, extent(bevel), relief), SIMD4(light.x, light.y, 0, 0), fill,
                    outline, glow, shadow
                ]
            )
        case .extrude(let face, let wall, let distance, let bevel, let light, let relief, let steps):
            let depth = simd_length(distance)
            let direction = depth > 0 ? distance / depth : .zero
            return (1, 0, [SIMD4(0, depth, Float(max(1, steps)), 0), SIMD4(direction.x, direction.y, extent(bevel), relief), SIMD4(light.x, light.y, 0, 0), face, wall, .zero, .zero])
        case .neon(let core, let gas, let bloom, let wall, let radius, let halo, let wallRadius, let offset, let power, let flicker, let time, let seed, _):
            return (
                2, seed,
                [
                    SIMD4(0, extent(radius), extent(wallRadius), max(0, power)), SIMD4(offset.x, offset.y, extent(halo), VisualizationStorage.unit(flicker)),
                    SIMD4(0, 0, 0, time.isFinite ? time.truncatingRemainder(dividingBy: 65_536) : 0), core, gas, bloom, wall
                ]
            )
        case .ink(let tint, let spread, let stroke, let scale, let stretch, let density, let paper, let seed):
            return (
                3, seed,
                [
                    SIMD4(0, extent(spread), max(0.125, scale), max(0, stroke)), SIMD4(stretch.x, stretch.y, 0, 0), SIMD4(VisualizationStorage.unit(density), VisualizationStorage.unit(paper), 0, 0),
                    tint, .zero, .zero, .zero
                ]
            )
        }
    }
}

public struct DryMedium: Sendable {
    public let color: SIMD4<Float>
    public let grainSize: Float
    public let pressureCurve: Float
    public let tiltResponse: Float
    public let opacity: Float
    public let pageOrigin: SIMD2<Float>
    public let coarseGrain: Float
    public let softKnee: Float
    public let seed: UInt32

    public init(
        color: SIMD4<Float>, grainSize: Float, pressureCurve: Float, tiltResponse: Float, opacity: Float, pageOrigin: SIMD2<Float> = .zero, coarseGrain: Float = 0.5, softKnee: Float = 0.12,
        seed: UInt32 = 0
    ) {
        self.color = color
        self.grainSize = max(0.125, grainSize)
        self.pressureCurve = max(0.01, pressureCurve)
        self.tiltResponse = tiltResponse
        self.opacity = VisualizationStorage.unit(opacity)
        self.pageOrigin = pageOrigin
        self.coarseGrain = VisualizationStorage.unit(coarseGrain)
        self.softKnee = max(0.001, softKnee)
        self.seed = seed
    }

    internal var uniforms: [SIMD4<Float>] { [SIMD4(grainSize, pressureCurve, tiltResponse, opacity), SIMD4(pageOrigin.x, pageOrigin.y, coarseGrain, softKnee)] }
}

public enum GlyphVisualization: Sendable {
    public struct Instance: Sendable {
        public let outline: GlyphOutline
        public let transform: simd_float4x4
        public let color: SIMD4<Float>

        public init(_ outline: GlyphOutline, clipTransform: simd_float4x4, color: SIMD4<Float>) {
            self.outline = outline
            transform = clipTransform
            self.color = color
        }
    }

    public enum Antialiasing: UInt32, Sendable {
        case four = 4
        case eight = 8
    }

    // --- [CURVES]

    public static func draw(
        _ instances: [Instance], into target: any MTLTexture, bands: UInt8 = 16, antialiasing: Antialiasing = .eight, embolden: Float = 0, padding: Float = 1, load: MTLLoadAction = .load
    ) throws(DomainError<MetalPipelineReason>) -> Pass {
        try VisualizationStorage.check(target, reading: [], usage: .renderTarget)
        let active = instances.filter { instance in !instance.outline.renderCurves.isEmpty }
        let packed = try geometry(active.map(\.outline), direct: true)
        let count = max(1, Int(bands))
        let offset = max(1e-6, padding)
        let extents = active.map { instance in instance.outline.bounds + SIMD4(-offset, -offset, 2 * offset, 2 * offset) }
        let placement = zip(active, extents).flatMap { instance, extent in [extent, instance.transform[0], instance.transform[1], instance.transform[2], instance.transform[3]] }
        try VisualizationStorage.require(
            extents.allSatisfy { extent in extent.indices.allSatisfy { extent[$0].isFinite } && extent.z > 0 && extent.w > 0 }, "Glyph bounds must be finite and have an area")
        let indices = zip(zip(active, extents), packed.spans).flatMap { instance, span -> [[UInt32]] in
            let (glyph, extent) = instance
            return [1, 0].flatMap { axis in
                (0..<count).map { band in
                    let step = extent[axis + 2] / Float(count)
                    let low = extent[axis] + Float(band) * step
                    let high = low + step
                    return glyph.outline.renderCurves.enumerated().compactMap { local, curve in curve.maximum[axis] >= low && curve.minimum[axis] <= high ? span.x + UInt32(local) : nil }
                }
            }
        }
        try VisualizationStorage.require(indices.reduce(UInt64(0)) { total, band in total + UInt64(band.count) } <= UInt64(UInt32.max), "Glyph band references exceed GPU range")
        let table = indices.reduce(into: (spans: [SIMD2<UInt32>](), items: [UInt32]())) { result, band in
            let begin = UInt32(result.items.count)
            result.items.append(contentsOf: band)
            result.spans.append(SIMD2(begin, UInt32(result.items.count)))
        }
        let entries = [
            "glyphs": try VisualizationStorage.shared(placement, on: target.device, label: "GlyphInstances"),
            "curves": try VisualizationStorage.shared(packed.curves, on: target.device, label: "GlyphCurves"),
            "bands": try VisualizationStorage.shared(table.spans, on: target.device, label: "GlyphBands"),
            "indices": try VisualizationStorage.shared(table.items, on: target.device, label: "GlyphBandIndices"),
            "colors": try VisualizationStorage.shared(active.map(\.color), on: target.device, label: "GlyphColors")
        ]
        let arguments = entries.mapValues { Pass.Argument.buffer($0) }.merging(
            ["config": .value(SIMD2(UInt32(count), antialiasing.rawValue)), "embolden": .value(VisualizationStorage.unit(embolden))], uniquingKeysWith: { first, _ in first })
        return Pass(
            vertex: "glyph_curves_vertex", fragment: "glyph_curves_fragment", into: target, vertexCount: 4, primitive: .triangleStrip, instances: active.count, blend: .premultipliedAlpha, load: load,
            arguments)
    }

    fileprivate static func geometry(_ outlines: [GlyphOutline], direct: Bool = false) throws(DomainError<MetalPipelineReason>) -> (spans: [SIMD2<UInt32>], curves: [SIMD4<Float>]) {
        let counts = outlines.map { outline in direct ? outline.renderCurves.count : outline.curves.count }
        let ends = counts.map(UInt64.init).reduce(UInt64(0), +)
        try VisualizationStorage.require(ends <= UInt64(UInt32.max) / 2, "Glyph curves exceed GPU index range")
        let ranges = counts.reduce(into: (offset: UInt32(0), spans: [SIMD2<UInt32>]())) { result, count in
            let end = result.offset + UInt32(count)
            result.spans.append(SIMD2(result.offset, end))
            result.offset = end
        }
        return (ranges.spans, outlines.flatMap { outline in direct ? outline.renderCurves.flatMap(\.uniforms) : outline.curves.flatMap(\.uniforms) })
    }

    // --- [PIGMENT]

    public static func dryMedia(_ pressureAndTilt: any MTLTexture, into target: any MTLTexture, medium: DryMedium) throws(DomainError<MetalPipelineReason>) -> Pass {
        try VisualizationStorage.check(target, reading: [pressureAndTilt])
        return Pass(
            "dry_media",
            [
                "output": .texture(target), "stroke": .texture(pressureAndTilt),
                "uniforms": .buffer(try VisualizationStorage.shared(medium.uniforms + [medium.color], on: target.device, label: "DryMedia")), "seed": .value(medium.seed)
            ], grid: .threads(VisualizationStorage.grid(target)))
    }
}
