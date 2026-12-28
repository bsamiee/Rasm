public import ChartsLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ColorScale: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Stop: Equatable, Sendable {
        public var share: Float
        public var color: SIMD4<Float>
    }

    @MemberwiseInit(.public) public struct Missing: Equatable, Sendable {
        public var color: SIMD4<Float> = .zero
        public var hatch: hatch_family = .lines
        public var ink: SIMD4<Float> = .zero
    }

    public var scale: value_scale
    public var stops: [Stop]
    public var blend: field_blend = .perceptual
    public var opacity: Float = 1
    public var missing: Missing = Missing()
    public var lines: chart_isolines? = nil
    public var smoothing: Float = 0
}

extension value_scale: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension hatch_family: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

extension chart_isolines: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { identical(lhs, rhs) } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ColorScale {
    public init(_ range: ClosedRange<Float>, colors: [SIMD4<Float>]) {
        let last = Float(max(colors.count - 1, 1))
        self.init(scale: value_scale(from: range.lowerBound, to: range.upperBound), stops: colors.enumerated().map { index, color in Stop(share: Float(index) / last, color: color) })
    }

    public func contoured(
        every interval: Float, from origin: Float = 0, heavyEvery count: Float = 5, widths: SIMD2<Float> = SIMD2(1, 1.8), ink: SIMD4<Float> = SIMD4(0.08, 0.08, 0.1, 1), banding: Float = 0.5
    ) -> Self {
        var contoured = self
        (contoured.scale.origin, contoured.scale.interval, contoured.scale.banding) = (origin, interval, held(banding, in: 0...1))
        contoured.lines = chart_isolines(origin: origin, interval: interval, every: max(1, count), widths: widths, ink: ink)
        return contoured
    }

    public func pass(
        _ values: any MTLTexture, in lane: field_lane = .x, covering coverage: field_lane = .w, toned tones: (any MTLTexture)? = nil, around labels: (any MTLTexture)? = nil,
        into target: any MTLTexture
    ) throws(RenderingError) -> Pass { try unsafe pass(values, in: lane, covering: coverage, toned: tones, around: labels, into: target) { _ in } }

    var knots: [field_knot] { stops.map { stop in field_knot(at: stop.share, value: SIMD4(stop.color.x, stop.color.y, stop.color.z, stop.color.w * held(opacity, in: 0...1))) } }

    @unsafe func pass(
        _ values: any MTLTexture, in lane: field_lane, covering coverage: field_lane, toned tones: (any MTLTexture)? = nil, around labels: (any MTLTexture)? = nil, into target: any MTLTexture,
        placing place: (inout ScaledPicture) -> Void
    ) throws(RenderingError) -> Pass {
        let isRising = zip(stops, stops.dropFirst()).allSatisfy { former, latter in former.share <= latter.share }
        let isDrawable = scale.transfer != .ranked && scale.lowest.isFinite && scale.highest.isFinite && (lines?.interval ?? 0) >= 0
        try RenderingError.require(!stops.isEmpty && isRising && isDrawable, .parameters)
        return unsafe ScaledPicture(values, on: scale, into: target).with { picture in
            unsafe (picture.record.missing, picture.record.hatch, picture.record.hatch_ink) = (missing.color, missing.hatch, missing.ink)
            unsafe (picture.record.value, picture.record.coverage, picture.record.smoothing) = (lane, coverage, held(smoothing, in: 0...1))
            unsafe picture.record.lines = lines ?? picture.record.lines
            unsafe (picture.tones, picture.labels) = (tones, labels)
            unsafe place(&picture)
        }.pass(knots, blend: blend)
    }
}
