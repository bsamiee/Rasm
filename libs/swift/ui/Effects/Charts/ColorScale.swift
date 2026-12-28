public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ColorScale: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Stop: Equatable, Sendable {
        public var share: Float
        public var color: LayerColor
    }

    @MemberwiseInit(.public) public struct Missing: Equatable, Sendable {
        public var color: LayerColor = .light(.zero)
        public var hatch: hatch_family = .lines
        public var ink: LayerColor = .light(.zero)
    }

    public var scale: value_scale
    public var stops: [Stop]
    public var blend: field_blend = .perceptual
    public var opacity: Float = 1
    public var missing: Missing = Missing()
    public var lines: chart_isolines? = nil
    public var ink: LayerColor? = nil
    public var smoothing: Float = 0
    public var ranks: Int = 256
}

extension hatch_family: NativeRecord {
    public static let lines = Self(
        angle: 0, origin: .zero, spacing: 1, shift: 0, pen: 0, wander: 0, wave: 2,
        marks: Stroke_marks(length: 0, width: 1, onset: 0, full: 1, breaking: 0, jitter: 0, shortening: 0, thinning: 0, unevenness: 0, leaning: 0, pressure: .zero, taper: .zero), dashes: 0,
        lengths: (0, 0, 0, 0, 0, 0))

    public static let dots = Self.lines.with { family in (family.dashes, family.lengths) = (2, (0, -1, 0, 0, 0, 0)) }
}

func held(_ value: Float, in range: ClosedRange<Float>) -> Float { min(max(value, range.lowerBound), range.upperBound) }

extension value_scale: NativeRecord {}

extension chart_isolines: NativeRecord {}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScale {
    public init(_ range: ClosedRange<Float>, colors: [SIMD4<Float>]) { self.init(range, colors: colors.map(LayerColor.light)) }

    public init(_ range: ClosedRange<Float>, colors: [LayerColor]) {
        let last = Float(max(colors.count - 1, 1))
        self.init(scale: value_scale(from: range.lowerBound, to: range.upperBound), stops: colors.enumerated().map { index, color in Stop(share: Float(index) / last, color: color) })
    }

    public func contoured(
        every interval: Float, from origin: Float = 0, heavyEvery count: Float = 5, widths: SIMD2<Float> = SIMD2(1, 1.8), ink: LayerColor = .light(SIMD4(0.08, 0.08, 0.1, 1)), banding: Float = 0.5
    ) -> Self {
        var contoured = self
        (contoured.scale.origin, contoured.scale.interval, contoured.scale.banding) = (origin, interval, held(banding, in: 0...1))
        (contoured.lines, contoured.ink) = (chart_isolines(origin: origin, interval: interval, every: max(1, count), widths: widths, ink: .zero), ink)
        return contoured
    }

    var authored: Set<Color> { (stops.map(\.color) + [missing.color, missing.ink] + [ink].compactMap(\.self)).reduce([]) { held, color in held.union(color.authored) } }

    func knots(in context: EffectContext) -> [field_knot] { stops.map { stop in field_knot(at: stop.share, value: stop.color.linear(in: context).faded(by: held(opacity, in: 0...1))) } }

    func isolines(in context: EffectContext) -> chart_isolines? { lines.map { lines in lines.with { drawn in drawn.ink = ink?.linear(in: context) ?? lines.ink } } }

    public func pass(
        _ values: any MTLTexture, in lane: field_lane = .x, covering coverage: field_lane = .w, lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil,
        around labels: (any MTLTexture)? = nil, into target: any MTLTexture, resolving context: EffectContext = .idle
    ) throws(RenderingError) -> Pass {
        let stretched = unsafe chart_scaled(scale, columns: UInt32(values.width), rows: UInt32(values.height), width: Float(target.width), height: Float(target.height))
        return try unsafe pass(values, in: lane, covering: coverage, lit: light, around: labels, into: target, laid: stretched, resolving: context)
    }

    @unsafe func pass(
        _ values: any MTLTexture, in lane: field_lane, covering coverage: field_lane, lit light: (picture: any MTLTexture, levels: SIMD2<Float>)? = nil, around labels: (any MTLTexture)? = nil,
        tinted tints: (any MTLTexture)? = nil, into target: any MTLTexture, laid laying: chart_scaled, resolving context: EffectContext
    ) throws(RenderingError) -> Pass {
        let isRising = zip(stops, stops.dropFirst()).allSatisfy { former, latter in former.share <= latter.share }
        try RenderingError.require(!stops.isEmpty && isRising && scale.lowest.isFinite && scale.highest.isFinite, .parameters)
        let knots = knots(in: context)
        var record = unsafe laying
        unsafe (record.scale, record.colors, record.lines) = (scale, field_response(of: knots, blend: blend), isolines(in: context) ?? laying.lines)
        unsafe (record.missing, record.hatch, record.hatch_ink) = (missing.color.linear(in: context), missing.hatch, missing.ink.linear(in: context))
        unsafe (record.value, record.coverage, record.smoothing) = (lane, coverage, held(smoothing, in: 0...1))
        unsafe record.tones = light?.levels ?? laying.tones
        nonisolated(unsafe) let scaled = unsafe record
        let reading: [chart_scaled_role: (any MTLTexture)?] = [.values: values, .labels: labels, .tones: light?.picture, .tints: tints]
        return .plan(
            Pass.Plan(reading: reading.mapValues { texture in texture.map { texture in .texture(texture) } }, writing: [.picture: .texture(target)], library: .bundle(EffectLibrary.bundle)) {
                [ranks] request, storage, size, refusal in
                unsafe knots.withUnsafeBufferPointer { knots in
                    let drawing = unsafe chart_scaled_drawing(scaled: scaled, ranks: UInt32(clamping: ranks), reserved: 0, knots: knots.baseAddress, knot_count: knots.count)
                    return unsafe withUnsafePointer(to: drawing) { drawing in unsafe chart_scaled_plan(drawing, request, storage, size, refusal) }
                }
            })
    }
}

extension SIMD4<Float> { func faded(by share: Float) -> Self { Self(x, y, z, w * share) } }

extension field_response {
    init(of knots: [field_knot], blend: field_blend) { self = unsafe Self(knots: field_knot_rows(first: nil, count: UInt32(knots.count), offset: 0), blend: blend, measure: .value) }
}
