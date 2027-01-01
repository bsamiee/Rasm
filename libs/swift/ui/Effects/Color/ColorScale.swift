public import ChartsLayout
public import Color
internal import Containers
internal import Encoding
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ColorScale: Equatable, Sendable {
    @DefaultedCodable @MemberwiseInit(.public) public struct Stop: Equatable, Sendable {
        public var share: Float
        public var color: EffectColor
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Missing: Equatable, Sendable {
        public var color: EffectColor = .light(.zero)
        public var hatch: shading_hatch_family = .lines
        public var ink: EffectColor = .light(.zero)
    }

    public var scale: shading_value_scale
    public var stops: [Stop]
    public var blend: field_blend = .perceptual
    public var opacity: Float = 1
    public var missing: Missing = Missing()
    public var lines: chart_isolines? = nil
    public var ink: EffectColor? = nil
    public var smoothing: Float = 0
    public var ranks: Int = 256
}

extension ColorScale {
    public init(_ range: ClosedRange<Float>, colors: [SIMD4<Float>]) { self.init(range, colors: colors.map { color in EffectColor.light(color) }) }

    public init(_ range: ClosedRange<Float>, colors: [EffectColor], blend: field_blend = .perceptual) {
        let last = Float(max(colors.count - 1, 1))
        let stops = colors.enumerated().map { index, color in Stop(share: Float(index) / last, color: color) }
        self.init(scale: shading_value_scale(from: range.lowerBound, to: range.upperBound), stops: stops, blend: blend)
    }

    var authoredColors: [EffectColor] { stops.map(\.color) + [missing.color, missing.ink] + [ink].compactMap(\.self) }

    var isDrawable: Bool { failure == nil }

    private var failure: RenderingError.Refusal? {
        let misplaced = stops.indices.first { row in !stops[row].share.isFinite || row > 0 && stops[row - 1].share > stops[row].share }
        return switch misplaced {
        case let row?: .init(.invalid, at: "stops[\(row)].share", row: row, stating: "Color stops need finite shares in ascending order")
        case nil where !scale.isProjectable: .init(.invalid, at: "scale", stating: "The scale must project its endpoints to finite coordinates")
        case nil where !opacity.isFinite: .init(.invalid, at: "opacity", stating: "A color scale needs finite opacity")
        case nil: .count(ranks, within: (scale.transfer == .ranked ? 2 : 0)...Int(chart_most_ranks), at: "ranks")
        }
    }

    public func contoured(
        every interval: Float, from origin: Float = 0, heavyEvery count: Float = 5, widths: SIMD2<Float> = SIMD2(1, 1.8), ink: EffectColor = .theme(.primary), banding: Float = 0.5,
        light: SIMD2<Float> = .zero, gap: Float = 0, minimum: Float = 0.25
    ) -> Self {
        var contoured = self
        (contoured.scale.origin, contoured.scale.interval, contoured.scale.banding) = (origin, interval, banding)
        (contoured.lines, contoured.ink) = (chart_isolines(origin: origin, interval: interval, every: count, widths: widths, ink: .zero, light: light, gap: gap, minimum: minimum), ink)
        return contoured
    }

    public func pass(
        _ values: any MTLTexture, in channel: field_lane = .x, covering coverage: field_lane = .w, covered: (any MTLTexture)? = nil, weight: field_lane? = nil,
        lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil, around labels: (any MTLTexture)? = nil, into target: any MTLTexture, resolving context: EffectContext = .idle
    ) throws(RenderingError) -> Pass {
        let stretched = unsafe chart_scaled(scale, columns: UInt32(values.width), rows: UInt32(values.height), width: Float(target.width), height: Float(target.height))
        return try unsafe pass(values, in: channel, covering: coverage, covered: covered, weight: weight, lit: light, around: labels, into: target, laid: stretched, resolving: context)
    }

    @unsafe func pass(
        _ values: any MTLTexture, in channel: field_lane, covering coverage: field_lane, covered: (any MTLTexture)? = nil, weight: field_lane? = nil,
        lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil, around labels: (any MTLTexture)? = nil, tinted tints: (any MTLTexture)? = nil, into target: any MTLTexture,
        laid laying: chart_scaled, resolving context: EffectContext
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(none: failure)
        let knots = knots(in: context)
        let (frame, lattice, edge, encoding, table) = unsafe (laying.frame, laying.lattice, laying.edge, laying.encoding, laying.ranks)
        let (lines, tones, sizing, divisor, tone) = unsafe (isolines(in: context) ?? laying.lines, light?.levels ?? laying.tones, laying.sizing, weight ?? laying.weight, laying.tone)
        let (background, hatch, ink) = (missing.color.sRGB(in: context), missing.hatch, missing.ink.sRGB(in: context))
        let width = UInt32(values.width)
        let reading: [chart_scaled_role: (any MTLTexture)?] = [.values: values, .covered: covered, .labels: labels, .tones: light?.picture, .tints: tints]
        return .plan(
            unsafe Pass.Plan(chart_scaled_plan, reading: .pictures(reading), writing: [.picture: .texture(target)], library: EffectLibrary.planLibrary) { [scale, blend, smoothing, ranks] arena in
                let scaled = unsafe chart_scaled(
                    frame: frame, lattice: lattice, scale: scale, lines: lines, edge: edge, encoding: encoding, ranks: table, colors: field_response(of: knots, blend: blend), missing: background,
                    hatch_ink: ink, tones: tones, smoothing: smoothing, sizing: sizing, value: channel, coverage: coverage, weight: divisor, tone: tone, weighted: weight == nil ? 0 : 1, hatch: hatch)
                return unsafe chart_scaled_drawing(scaled: scaled.held, ranks: UInt32(ranks), width: width, knots: arena.buffer(knots), knot_count: knots.count)
            })
    }

    func answer(in context: EffectContext, from source: shading_value_scale? = nil) -> @Sendable (Float) -> SIMD4<Float>? {
        let (knots, scale, blend, axis) = (knots(in: context), scale, blend, shading_value_scale_axis(scale))
        return { value in
            let share = source.map { source in shading_value_scale_share_from(scale, source, value) } ?? scale.share(of: value)
            let banded = scale.interval > 0 && scale.banding > 0 ? share + scale.banding * (shading_value_scale_band(scale, axis, share).share - share) : share
            return value.isFinite && banded.isFinite
                ? knots.withUnsafeBufferPointer { knots in
                    let rows = unsafe field_knot_rows(first: knots.baseAddress, count: UInt32(knots.count), offset: 0)
                    return unsafe field_response_at(field_response(knots: rows, blend: blend, measure: .value), SIMD4(repeating: banded))
                } : nil
        }
    }

    func knots(in context: EffectContext) -> [field_knot] {
        stops.isEmpty ? [field_knot(at: 0, value: SIMD4<Float>.zero)] : stops.map { stop in field_knot(at: stop.share, value: stop.color.sRGB(in: context).faded(by: opacity)) }
    }
    func isolines(in context: EffectContext) -> chart_isolines? { lines.map { lines in lines.with { drawn in drawn.ink = ink?.sRGB(in: context) ?? lines.ink } } }
}

extension ColorScale: Ranged {
    public func refusals(in _: Void) -> [RenderingError.Refusal] {
        let parts: [[RenderingError.Refusal]] = unsafe [scale.refusals, lines.refusals, missing.hatch.refusals, chart_scaled.refusals(of: smoothing, at: \.smoothing)]
        return Array(parts.joined()) + [failure].compactMap(\.self)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension field_response {
    init(of knots: [field_knot], blend: field_blend) { unsafe self.init(knots: field_knot_rows(first: nil, count: UInt32(knots.count), offset: 0), blend: blend, measure: .value) }
}
