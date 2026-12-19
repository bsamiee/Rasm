internal import Algorithms
public import CoreGraphics
public import CoreText
internal import EffectsLayout
internal import Foundation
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
    internal let bounds: SIMD4<Float>
    private let spans: [Range<Int>]
    private let maximumResidualSquared: Float
    private let cornerCosine: Float

    public init(contours: [[VectorSegment]], cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        let tolerance = cubicTolerance.isFinite && cubicTolerance > 0 ? cubicTolerance : 0.001
        maximumResidualSquared = 108 * tolerance * tolerance
        self.cornerCosine = cornerCosine.isFinite ? min(max(cornerCosine, -1), 1) : 0.85
        let exact = contours.map { contour in
            contour.map { segment -> RenderCurve in
                switch segment {
                case .line(let start, let end): RenderCurve(start: start, control: start * 0.5 + end * 0.5, cubic: nil, end: end)
                case .quadratic(let start, let control, let end): RenderCurve(start: start, control: control, cubic: nil, end: end)
                case .cubic(let start, let first, let second, let end): RenderCurve(start: start, control: first, cubic: second, end: end)
                }
            }.filter(\.isFinite)
        }
        let offsets: [Int] = exact.map(\.count).reductions(Int.zero, +)
        spans = offsets.adjacentPairs().map { start, end in start..<end }
        let renderCurves = exact.flatMap(\.self)
        self.renderCurves = renderCurves
        let lower = renderCurves.map(\.minimum).reduce(SIMD2<Float>(repeating: .infinity), simd_min)
        let upper = renderCurves.map(\.maximum).reduce(SIMD2<Float>(repeating: -.infinity), simd_max)
        bounds = renderCurves.isEmpty ? .zero : SIMD4(lower.x, lower.y, upper.x - lower.x, upper.y - lower.y)
    }

    internal var curves: [Curve] {
        spans.flatMap { span -> [Curve] in
            let edges = renderCurves[span].flatMap { curve -> [(SIMD2<Float>, SIMD2<Float>, SIMD2<Float>)] in
                curve.cubic.map { second in Self.quadratics(curve.start, curve.control, second, curve.end, maximumResidualSquared: maximumResidualSquared, attempts: 12) } ?? [
                    (curve.start, curve.control, curve.end)
                ]
            }.filter { start, control, end in (start != end || start != control) && [start, control, end].allSatisfy { point in point.x.isFinite && point.y.isFinite } }
            let corners = zip(edges, edges.dropFirst() + edges.prefix(1)).map { prior, next in
                let incoming = prior.2 - prior.1
                let outgoing = next.1 - next.0
                return simd_dot(incoming, outgoing) < cornerCosine * simd_length(incoming) * simd_length(outgoing)
            }
            let loop = zip(edges, corners)
            let seam = corners.firstIndex(of: true).map { $0 + 1 } ?? 0
            let coloring = Array(loop.dropFirst(seam)) + Array(loop.prefix(seam))
            let cornerCount = corners.count(where: { $0 })
            let channels: [UInt32] = [3, 6, 5]
            let runs = coloring.lazy.reductions(0) { offset, edge in offset + (edge.1 ? 1 : 0) }
            return zip(coloring, runs).flatMap { entry, run -> [Curve] in
                let edge = entry.0
                let lane = run % channels.count
                let channel = cornerCount < 2 ? 7 : channels[run == cornerCount - 1 && lane == 0 ? 1 : lane]
                return VectorGeometry.splitQuadraticMonotonic(edge.0, edge.1, edge.2).map { piece in Curve(start: piece.p0, control: piece.p1, end: piece.p2, channel: channel) }
            }
        }
    }

    public init(font: CTFont, glyph: CGGlyph, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        self.init(path: CTFontCreatePathForGlyph(font, glyph, nil), cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
    }

    fileprivate init(path: CGPath?, cubicTolerance: Float = 0.001, cornerCosine: Float = 0.85) {
        var contours: [[VectorSegment]] = []
        var contour: [VectorSegment] = []
        var previous = SIMD2<Float>.zero
        var start = SIMD2<Float>.zero
        unsafe path?.applyWithBlock { pointer in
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
        self.init(contours: contours + [contour], cubicTolerance: cubicTolerance, cornerCosine: cornerCosine)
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

    public static func build(_ outlines: [GlyphOutline], tile: SIMD2<UInt16>, columns: UInt16, distanceRange: Float, on device: any MTLDevice) throws(RenderingError) -> (atlas: Self, pass: Pass) {
        let pad = ceil(distanceRange) + 1
        try RenderingError.require(!outlines.isEmpty && columns > 0 && distanceRange.isFinite && distanceRange > 0 && Float(min(tile.x, tile.y)) > 2 * pad, .parameters)
        let wide = min(Int(columns), outlines.count)
        let high = (outlines.count - 1) / wide + 1
        try RenderingError.require(high <= Int(Int32.max) / Int(tile.y), .capacity(high, limit: Int(Int32.max) / Int(tile.y)))
        let bounds = SIMD2(Int(tile.x), Int(tile.y))
        let descriptor = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: wide * bounds.x, height: high * bounds.y, mipmapped: false)
        descriptor.storageMode = .private
        descriptor.usage = [.shaderRead, .shaderWrite]
        let texture = try device.texture(descriptor, label: "GlyphAtlas")
        let payload = try GlyphVisualization.geometry(outlines.map(\.curves), uniforms: \.uniforms)
        let maps = outlines.map { outline -> SIMD4<Float> in
            let extent = simd_max(outline.bounds.highHalf, SIMD2<Float>(repeating: 1e-6))
            let interior = SIMD2(Float(tile.x), Float(tile.y)) - 2 * pad
            let by = interior / extent
            let scale = min(by.x, by.y)
            let origin = (SIMD2(Float(tile.x), Float(tile.y)) - extent * scale) * 0.5 - outline.bounds.lowHalf * scale
            return SIMD4(origin.x, origin.y, scale, 0)
        }
        let pass = EffectLibrary.pass(
            "glyph_atlas", textures: [texture],
            buffers: [
                .buffer(try device.buffer(copying: payload.curves.span, label: "GlyphOutline")), .buffer(try device.buffer(copying: payload.spans.span, label: "GlyphRanges")),
                .buffer(try device.buffer(copying: maps.span, label: "GlyphMaps")), .value(SIMD4(UInt32(wide), UInt32(tile.x), UInt32(tile.y), 0)), .value(distanceRange)
            ], grid: .threads(RasterVisualization.grid(bounds.x, bounds.y, outlines.count)))
        return (Self(texture: texture, tile: bounds, columns: wide, glyphCount: outlines.count, distanceRange: distanceRange), pass)
    }

    public func render(glyph index: Int, into target: any MTLTexture, style: GlyphFieldStyle) throws(RenderingError) -> Pass {
        try target.validateWrite(inputs: [texture], matchingSize: false)
        try RenderingError.require((0..<glyphCount).contains(index), .parameters)
        let crop = SIMD4(Float((index % columns) * tile.x), Float((index / columns) * tile.y), Float(tile.x), Float(tile.y))
        let (kernel, seed, controls) = style.uniforms(crop: crop, reach: distanceRange)
        let cuts = style.cuts
        try RenderingError.require(cuts.count <= Int(UInt32.max), .capacity(cuts.count, limit: Int(UInt32.max)))
        return EffectLibrary.pass(
            kernel, textures: [target, texture], buffers: [.value(controls), .value(SIMD2(seed, UInt32(cuts.count))), .buffer(try target.device.buffer(copying: cuts.span, label: "TubeBreaks"))])
    }
}

public enum GlyphFieldStyle: Sendable {
    public struct NeonResponse: Equatable, Sendable {
        public var coreGain: Float
        public var gasGain: Float
        public var bloomGain: Float
        public var bloomAtBreak: Float
        public var gasFalloff: Float
        public var gasOpacity: Float
        public var luminousOpacity: Float
        public var haloShoulder: Float

        public init(
            coreGain: Float = 1.35, gasGain: Float = 1.15, bloomGain: Float = 0.72, bloomAtBreak: Float = 0.55, gasFalloff: Float = 2, gasOpacity: Float = 0.85, luminousOpacity: Float = 1.15,
            haloShoulder: Float = 0.8
        ) {
            self.coreGain = coreGain
            self.gasGain = gasGain
            self.bloomGain = bloomGain
            self.bloomAtBreak = bloomAtBreak
            self.gasFalloff = gasFalloff
            self.gasOpacity = gasOpacity
            self.luminousOpacity = luminousOpacity
            self.haloShoulder = haloShoulder
        }
    }

    public struct InkResponse: Equatable, Sendable {
        public var settledDeposit: Float
        public var paperGrain: Float
        public var centerDepletion: Float
        public var bleedShare: Float

        public init(settledDeposit: Float = 0.65, paperGrain: Float = 0.35, centerDepletion: Float = 0.2, bleedShare: Float = 0.45) {
            self.settledDeposit = settledDeposit
            self.paperGrain = paperGrain
            self.centerDepletion = centerDepletion
            self.bleedShare = bleedShare
        }
    }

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
        flicker: Float = 0, time: Float = 0, seed: UInt32 = 0, breaks: [TubeBreak] = [], coreShare: Float = 0.65, haloFalloff: Float = 3, flickerRate: Float = 24, wallLight: Float = 0.4675,
        response: NeonResponse = NeonResponse())
    case ink(
        tint: SIMD4<Float>, spread: Float, strokeWidth: Float, fiberScale: Float, fiberStretch: SIMD2<Float> = SIMD2(1, 3), density: Float = 0.85, paperHeight: Float = 0.5, seed: UInt32 = 0,
        response: InkResponse = InkResponse())

    fileprivate var cuts: [SIMD4<Float>] {
        switch self {
        case .neon(_, _, _, _, _, _, _, _, _, _, _, _, let breaks, _, _, _, _, _): breaks.map { gap in SIMD4(gap.center.x, gap.center.y, gap.radius, 0) }
        case .finish, .extrude, .ink: []
        }
    }

    fileprivate func uniforms(crop: SIMD4<Float>, reach: Float) -> (kernel: String, seed: UInt32, controls: GlyphStyleRecord) {
        let extent = { (value: Float) in min(max(value, 0), reach) }
        switch self {
        case .finish(let fill, let weight, let outline, let stroke, let glow, let halo, let shadow, let offset, let feather, let bevel, let relief, let light):
            return (
                "glyph_shade_finish", 0,
                GlyphStyleRecord(
                    crop: crop, geometry: SIMD4(min(max(weight, -reach), reach), extent(stroke), extent(halo), extent(feather)), optics: SIMD4(offset.x, offset.y, extent(bevel), relief),
                    light: SIMD4(light.x, light.y, 0, 0), face: fill, outline: outline, glow: glow, shadow: shadow, neon: .init(), ink: .init())
            )
        case .extrude(let face, let wall, let distance, let bevel, let light, let relief, let steps):
            let depth = simd_length(distance)
            let direction = depth > 0 ? distance / depth : .zero
            return (
                "glyph_shade_extrude", 0,
                GlyphStyleRecord(
                    crop: crop, geometry: SIMD4(0, depth, Float(max(1, steps)), 0), optics: SIMD4(direction.x, direction.y, extent(bevel), relief), light: SIMD4(light.x, light.y, 0, 0), face: face,
                    outline: wall, glow: .zero, shadow: .zero, neon: .init(), ink: .init())
            )
        case .neon(
            let core, let gas, let bloom, let wall, let radius, let halo, let wallRadius, let offset, let power, let flicker, let time, let seed, _, let share, let falloff, let rate, let bounce,
            let response):
            let turns = Double(time) * Double(max(0, rate))
            let period = Double(Int(UInt16.max) + 1)
            let phase = turns.isFinite ? Float(turns.truncatingRemainder(dividingBy: period)) : 0
            return (
                "glyph_shade_neon", seed,
                GlyphStyleRecord(
                    crop: crop, geometry: SIMD4(0, extent(radius), extent(wallRadius), max(0, power)), optics: SIMD4(offset.x, offset.y, extent(halo), RasterVisualization.unit(flicker)),
                    light: SIMD4(RasterVisualization.unit(share), falloff.isFinite ? max(0, falloff) : 0, RasterVisualization.unit(bounce), phase), face: core, outline: gas, glow: bloom, shadow: wall,
                    neon: .init(
                        core_gain: max(0, response.coreGain), gas_gain: max(0, response.gasGain), bloom_gain: max(0, response.bloomGain),
                        bloom_at_break: RasterVisualization.unit(response.bloomAtBreak), gas_falloff: max(0, response.gasFalloff), gas_opacity: RasterVisualization.unit(response.gasOpacity),
                        luminous_opacity: max(0, response.luminousOpacity), halo_shoulder: RasterVisualization.unit(response.haloShoulder)), ink: .init())
            )
        case .ink(let tint, let spread, let stroke, let scale, let stretch, let density, let paper, let seed, let response):
            return (
                "glyph_shade_ink", seed,
                GlyphStyleRecord(
                    crop: crop, geometry: SIMD4(0, extent(spread), max(0.125, scale), max(0, stroke)), optics: SIMD4(stretch.x, stretch.y, 0, 0),
                    light: SIMD4(RasterVisualization.unit(density), RasterVisualization.unit(paper), 0, 0), face: tint, outline: .zero, glow: .zero, shadow: .zero, neon: .init(),
                    ink: .init(
                        settled_deposit: RasterVisualization.unit(response.settledDeposit), paper_grain: max(0, response.paperGrain), center_depletion: max(0, response.centerDepletion),
                        bleed_share: max(0, response.bleedShare)))
            )
        }
    }
}

public struct DryMedium: Sendable {
    public struct Substrate: Sendable {
        public let height: any MTLTexture
        public let pageBounds: CGRect
        public let heightRange: ClosedRange<Float>

        public init(height: any MTLTexture, heightRange: ClosedRange<Float>, pageBounds: CGRect? = nil) {
            let bounds = pageBounds ?? CGRect(x: 0, y: 0, width: height.width, height: height.height)
            let range = heightRange.upperBound - heightRange.lowerBound
            precondition([bounds.minX, bounds.minY, bounds.width, bounds.height].allSatisfy { Float($0).isFinite } && bounds.width > 0 && bounds.height > 0)
            precondition(heightRange.lowerBound.isFinite && range.isFinite && range > 0 && !height.pixelFormat.appliesSRGBTransfer)
            self.height = height
            self.heightRange = heightRange
            self.pageBounds = bounds
        }

        internal var bounds: Pass.Argument { .value(SIMD4(Float(pageBounds.minX), Float(pageBounds.minY), Float(pageBounds.width), Float(pageBounds.height))) }
        internal var scale: Pass.Argument { .value(SIMD2(heightRange.lowerBound, heightRange.upperBound - heightRange.lowerBound)) }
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

    internal var uniforms: DryMediaRecord { .init(grain: SIMD4(grainSize, pressureCurve, tiltResponse, opacity), paper: SIMD4(pageOrigin.x, pageOrigin.y, coarseGrain, softness), color: color) }
}

public enum GlyphVisualization: Sendable {
    fileprivate struct Bitmap: Sendable {
        let bounds: SIMD4<Float>
        let size: SIMD2<UInt32>
        let pixels: [UInt32]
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

    public struct Instance: Sendable {
        fileprivate let shape: Shape
        public let transform: simd_float4x4
        public let color: SIMD4<Float>
        public let sourceIndex: Int?

        public var outline: GlyphOutline? {
            switch shape {
            case .outline(let outline): outline
            case .bitmap: nil
            }
        }

        public init(_ outline: GlyphOutline, clipTransform: simd_float4x4, color: SIMD4<Float>, sourceIndex: Int = 0) {
            self.init(.outline(outline), clipTransform: clipTransform, color: color, sourceIndex: sourceIndex)
        }

        fileprivate init(_ shape: Shape, clipTransform: simd_float4x4, color: SIMD4<Float>, sourceIndex: Int?) {
            self.shape = shape
            transform = clipTransform
            self.color = color
            self.sourceIndex = sourceIndex
        }

        fileprivate var bitmap: Bitmap? {
            switch shape {
            case .outline: nil
            case .bitmap(let bitmap): bitmap
            }
        }
    }

    public enum Antialiasing: UInt32, Sendable {
        case four = 4
        case eight = 8
    }

    private struct DrawInstance: BitwiseCopyable {
        let extent: SIMD4<Float>
        let transform: simd_float4x4
        let bitmapBounds: SIMD4<Float>
        let bitmap: SIMD4<UInt32>
    }

    // --- [SHAPING]

    public static func instances(
        in lines: [(line: CTLine, clipTransform: simd_float4x4)], source: String, color: SIMD4<Float>, rasterScale: CGFloat = 1, rasterColorSpace: CGColorSpace? = nil
    ) throws(RenderingError) -> [Instance] {
        try RenderingError.require(rasterScale.isFinite && rasterScale > 0, .parameters)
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
        let workingSpace = rasterColorSpace ?? CGColorSpace(name: CGColorSpace.linearSRGB)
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
                    let bounds = (paths.map(\.boundingBoxOfPath) + raster.map(\.bounds)).reduce(CGRect.null) { partial, next in partial.union(next) }
                    let bitmap = try Self.bitmap(in: bounds, scale: rasterScale, space: workingSpace) { context in
                        context.setFillColor(red: CGFloat(color.x), green: CGFloat(color.y), blue: CGFloat(color.z), alpha: 1)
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
        let stride = MemoryLayout<UInt32>.stride
        switch (UInt32(exactly: area.width), UInt32(exactly: area.height), space) {
        case (let width?, let height?, let space?) where width > 0 && height > 0 && width <= UInt32.max / height:
            let format = CGBitmapInfo(alpha: .premultipliedLast, byteOrder: .order32Big)
            switch unsafe CGContext(data: nil, width: Int(width), height: Int(height), bitsPerComponent: UInt8.bitWidth, bytesPerRow: Int(width) * stride, space: space, bitmapInfo: format) {
            case let context?:
                context.clear(CGRect(x: 0, y: 0, width: Int(width), height: Int(height)))
                context.translateBy(x: -area.minX, y: -area.minY)
                context.scaleBy(x: scale, y: scale)
                draw(context)
                switch unsafe context.data {
                case let data?:
                    let pixels = unsafe Array(UnsafeBufferPointer(start: data.assumingMemoryBound(to: UInt32.self), count: Int(width) * Int(height)))
                    let local = SIMD4(Float(area.minX / scale), Float(area.minY / scale), Float(area.width / scale), Float(area.height / scale))
                    return Bitmap(bounds: local, size: SIMD2(width, height), pixels: pixels)
                case nil: throw .init(.unavailable(.bitmapContext(width: Int(width), height: Int(height))))
                }
            case nil: throw .init(.unavailable(.bitmapContext(width: Int(width), height: Int(height))))
            }
        default: throw .init(.unmet(.parameters))
        }
    }

    // --- [CURVES]

    public static func draw(
        _ instances: [Instance], into target: any MTLTexture, bands: UInt8 = 16, antialiasing: Antialiasing = .eight, embolden: Float = 0, padding: Float = 1, reveal: GlyphRevealEffect? = nil,
        load: MTLLoadAction = .load
    ) throws(RenderingError) -> Pass {
        try target.validateWrite(usage: .renderTarget)
        let active = instances.compactMap { instance -> (Instance, Float)? in
            let phase = instance.sourceIndex.flatMap { reveal?.progress(at: $0) } ?? 1
            return phase > 0 && instance.outline?.renderCurves.isEmpty != true ? (instance, phase) : nil
        }
        let packed = try geometry(active.map { $0.0.outline?.renderCurves ?? [] }, uniforms: \.uniforms)
        let bitmapOffsets = active.map { UInt64($0.0.bitmap?.pixels.count ?? 0) }.reductions(UInt64(0), +)
        let bitmapLimit = min(Int(UInt32.max), target.device.maxBufferLength / MemoryLayout<UInt32>.stride)
        try RenderingError.require((bitmapOffsets.last ?? 0) <= UInt64(bitmapLimit), .capacity(Int(clamping: bitmapOffsets.last ?? 0), limit: bitmapLimit))
        let count = max(1, Int(bands))
        let offset = max(1e-6, padding)
        let bold = RasterVisualization.unit(embolden)
        let (rise, blur, grain, softness) = (reveal?.profile ?? .fade).controls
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
        let placement = zip(zip(active, extents), bitmapOffsets).map { placed, offset in
            let (entry, extent) = placed
            let bitmap = entry.0.bitmap
            return DrawInstance(extent: extent, transform: entry.0.transform, bitmapBounds: bitmap?.bounds ?? .zero, bitmap: SIMD4(UInt32(offset), bitmap?.size.x ?? 0, bitmap?.size.y ?? 0, 0))
        }
        try RenderingError.require(extents.allSatisfy { extent in extent.indices.allSatisfy { extent[$0].isFinite } && extent.z > 0 && extent.w > 0 }, .parameters)
        let indices = zip(zip(active, extents), packed.spans).flatMap { instance, span -> [[UInt32]] in
            let (entry, extent) = instance
            let curves = (entry.0.outline?.renderCurves ?? []).enumerated().map { index, curve in (index: UInt32(index), low: curve.minimum, high: curve.maximum) }
            return [1, 0].flatMap { axis -> [[UInt32]] in
                let reaching = curves.sorted { first, second in first.high[1 - axis] > second.high[1 - axis] }
                return (0..<count).map { band in
                    let step = extent[axis + 2] / Float(count)
                    let low = extent[axis] + Float(band) * step
                    let high = low + step
                    return Array(reaching.lazy.filter { curve in curve.high[axis] >= low && curve.low[axis] <= high }.map { span.x + $0.index })
                }
            }
        }
        let spans = try RasterVisualization.spans(indices)
        let colors = active.flatMap { instance, phase in [instance.color, SIMD4(phase, (1 - phase) * rise, (1 - phase) * blur, grain > 0 ? max(1, grain) : 0)] }
        let device = target.device
        let arguments = Pass.bindings(buffers: [
            .buffer(try device.buffer(copying: placement.span, label: "GlyphInstances")), .buffer(try device.buffer(copying: packed.curves.span, label: "GlyphCurves")),
            .buffer(try device.buffer(copying: spans.span, label: "GlyphBands")), .buffer(try device.buffer(copying: indices.flatMap(\.self).span, label: "GlyphBandIndices")),
            .buffer(try device.buffer(copying: colors.span, label: "GlyphAppearance")), .value(SIMD2(UInt32(count), antialiasing.rawValue)), .value(SIMD2(bold, softness)), .value(clipStep),
            .buffer(try device.buffer(copying: active.flatMap { $0.0.bitmap?.pixels ?? [] }.span, label: "GlyphBitmapPixels"))
        ])
        return Pass(
            vertex: "glyph_curves_vertex", fragment: "glyph_curves_fragment", into: target, vertexCount: 4, primitive: .triangleStrip, instances: active.count, blend: .premultipliedAlpha, load: load,
            library: .bundle(EffectLibrary.bundle), sharedBindings: arguments)
    }

    fileprivate static func geometry<Curve>(_ outlines: [[Curve]], uniforms: (Curve) -> [SIMD4<Float>]) throws(RenderingError) -> (spans: [SIMD2<UInt32>], curves: [SIMD4<Float>]) {
        (try RasterVisualization.spans(outlines, limit: Int(UInt32.max / 2)), outlines.flatMap { $0.flatMap(uniforms) })
    }

    // --- [PIGMENT]

    public static func dryMedia(_ stroke: any MTLTexture, into target: any MTLTexture, medium: DryMedium, substrate: DryMedium.Substrate? = nil) throws(RenderingError) -> Pass {
        let inputs = [stroke, substrate?.height].compactMap(\.self)
        try target.validateWrite(inputs: inputs, matchingSize: false)
        let buffers: [Pass.Argument] = [.value(medium.uniforms), .value(medium.seed)] + (substrate.map { [$0.bounds, $0.scale] } ?? [])
        return EffectLibrary.pass("dry_media", textures: [target] + inputs, buffers: buffers, constants: [0: .bool(substrate != nil)])
    }
}
