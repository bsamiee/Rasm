public import ChartsLayout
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

    public func contoured(
        every interval: Float, from origin: Float = 0, heavyEvery count: Float = 5, widths: SIMD2<Float> = SIMD2(1, 1.8), ink: EffectColor = .light(SIMD4(0.08, 0.08, 0.1, 1)), banding: Float = 0.5,
        light: SIMD2<Float> = .zero, gap: Float = 0, minimum: Float = 0.25
    ) -> Self {
        var contoured = self
        (contoured.scale.origin, contoured.scale.interval, contoured.scale.banding) = (origin, interval, banding)
        (contoured.lines, contoured.ink) = (chart_isolines(origin: origin, interval: interval, every: count, widths: widths, ink: .zero, light: light, gap: gap, minimum: minimum), ink)
        return contoured
    }

    var authoredColors: [EffectColor] { stops.map(\.color) + [missing.color, missing.ink] + [ink].compactMap(\.self) }

    func knots(in context: EffectContext) -> [field_knot] { stops.map { stop in field_knot(at: stop.share, value: stop.color.sRGB(in: context).faded(by: opacity)) } }

    var isDrawable: Bool {
        let shares = stops.map(\.share)
        return shares.allSatisfy(\.isFinite) && zip(shares, shares.dropFirst()).allSatisfy { former, latter in former <= latter } && scale.isProjectable && opacity.isFinite
    }

    func answer(in context: EffectContext, from source: shading_value_scale? = nil) -> @Sendable (Float) -> SIMD4<Float>? {
        let (knots, scale, blend, axis) = (knots(in: context), scale, blend, shading_value_scale_axis(scale))
        return { value in
            let share = source.map { source in shading_value_scale_share_from(scale, source, value) } ?? scale.share(of: value)
            let banded = scale.interval > 0 && scale.banding > 0 ? share + scale.banding * (shading_value_scale_band(scale, axis, share).share - share) : share
            let answered = knots.withUnsafeBufferPointer { knots in
                let rows = unsafe field_knot_rows(first: knots.baseAddress, count: UInt32(knots.count), offset: 0)
                return unsafe field_response_at(field_response(knots: rows, blend: blend, measure: .value), SIMD4(repeating: banded))
            }
            return value.isFinite && banded.isFinite && !knots.isEmpty ? answered : nil
        }
    }

    func isolines(in context: EffectContext) -> chart_isolines? { lines.map { lines in lines.with { drawn in drawn.ink = ink?.sRGB(in: context) ?? lines.ink } } }

    public func pass(
        _ values: any MTLTexture, in channel: field_lane = .x, covering coverage: field_lane = .w, lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil,
        around labels: (any MTLTexture)? = nil, into target: any MTLTexture, resolving context: EffectContext = .idle
    ) throws(RenderingError) -> Pass {
        let stretched = unsafe chart_scaled(scale, columns: UInt32(values.width), rows: UInt32(values.height), width: Float(target.width), height: Float(target.height))
        return try unsafe pass(values, in: channel, covering: coverage, lit: light, around: labels, into: target, laid: stretched, resolving: context)
    }

    @unsafe func pass(
        _ values: any MTLTexture, in channel: field_lane, covering coverage: field_lane, lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil, around labels: (any MTLTexture)? = nil,
        tinted tints: (any MTLTexture)? = nil, into target: any MTLTexture, laid laying: chart_scaled, resolving context: EffectContext
    ) throws(RenderingError) -> Pass {
        try RenderingError.require(isDrawable, .parameters)
        let knots = stops.isEmpty ? [field_knot(at: 0, value: SIMD4<Float>.zero)] : knots(in: context)
        var record = unsafe laying
        unsafe (record.scale, record.colors, record.lines) = (scale, field_response(of: knots, blend: blend), isolines(in: context) ?? laying.lines)
        unsafe (record.missing, record.hatch, record.hatch_ink) = (missing.color.sRGB(in: context), missing.hatch, missing.ink.sRGB(in: context))
        unsafe (record.value, record.coverage, record.smoothing) = (channel, coverage, smoothing)
        unsafe record.tones = light?.levels ?? laying.tones
        let width = UInt32(values.width)
        nonisolated(unsafe) let scaled = unsafe record.held
        let reading: [chart_scaled_role: (any MTLTexture)?] = [.values: values, .labels: labels, .tones: light?.picture, .tints: tints]
        return .plan(
            Pass.Plan(reading: .pictures(reading), writing: [.picture: .texture(target)], library: EffectLibrary.planLibrary) {
                [ranks] request, storage, size, refusal in
                knots.withUnsafeBufferPointer { knots in
                    let drawing = unsafe chart_scaled_drawing(scaled: scaled, ranks: UInt32(clamping: ranks), width: width, knots: knots.baseAddress, knot_count: knots.count)
                    return withUnsafePointer(to: drawing) { drawing in unsafe chart_scaled_plan(drawing, request, storage, size, refusal) }
                }
            })
    }
}

extension ColorScale: Ranged {
    public func refusals(in _: Void) -> [RenderingError.Refusal] {
        let parts: [[RenderingError.Refusal]] = unsafe [scale.refusals, lines.refusals, missing.hatch.refusals, chart_scaled.refusals(of: smoothing, at: \.smoothing)]
        return Array(parts.joined())
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension field_response {
    init(of knots: [field_knot], blend: field_blend) { unsafe self.init(knots: field_knot_rows(first: nil, count: UInt32(knots.count), offset: 0), blend: blend, measure: .value) }
}
