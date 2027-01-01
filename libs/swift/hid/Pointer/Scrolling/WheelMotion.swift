internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelMotion: Equatable, Sendable {
    private enum Response: Equatable, Sendable {
        case wheel(WheelTransfer, pointsPerLine: Double, minimumLines: Double)
        case thumb(AccelerationCurve, initial: Double)
    }

    private struct Packet: Equatable, Sendable {
        let units: Int128
        let points: Double
        var used: Int128 = 0
        var delivered = 0.0

        var remaining: Int128 { units - used }

        consuming func taking(_ amount: Int128, carrying carry: Double = 0) throws(PointerError) -> (rest: Self?, distance: Double) {
            used += amount
            let target = used == units ? points : points.scaled(by: Double(used), dividedBy: Double(units))
            let delta = try (carry + (target - delivered)).finite
            delivered += delta - carry
            return (remaining == 0 ? nil : self, delta)
        }
    }

    private let response: Response
    private var subdivision: WheelSubdivision
    private var history: WheelHistory
    private var packet: Packet?
    private var direction: FloatingPointSign?
    private var accumulated: Duration? = .zero

    public init(_ subdivision: WheelSubdivision, wheel: WheelTransfer, pointsPerLine: Double, minimumLines: Double, span: Duration = WheelHistory().span) throws(PointerError) {
        try Range.positive.check(pointsPerLine)
        try Range.nonnegative.check(minimumLines)
        self.subdivision = subdivision
        response = .wheel(wheel, pointsPerLine: pointsPerLine, minimumLines: minimumLines)
        history = WheelHistory(span: span)
    }

    public init(_ subdivision: WheelSubdivision, thumbReference: Double, using parameters: ParametricCurve) throws(PointerError) {
        let calibration = try CurveCalibration(thumbReference: thumbReference)
        self.subdivision = subdivision
        response = .thumb(.parametric(parameters), initial: try calibration.value(at: 0, using: parameters))
        history = WheelHistory()
    }

    public mutating func receive(_ count: Int64, elapsed: Duration?) throws(PointerError) -> (steps: Double, points: Double) {
        switch (count, try elapsed?.forward) {
        case (0, _): return (0, 0)
        case (_, nil) where self.direction != nil: throw .missingInterval
        default: break
        }
        let direction: FloatingPointSign = count < 0 ? .minus : .plus
        let continuing = subdivision.delivery == .wholeSteps || direction == self.direction
        let gap = try Self.interval(elapsed, after: continuing ? accumulated : .zero)
        let (next, steps, units) = subdivision.dividing(count)
        let interval = gap ?? .zero
        let output: (points: Double, elapsed: Duration?) =
            switch (units, response) {
            case (0, _): (0, gap)
            case (_, .wheel(let transfer, let scale, let minimum)):
                try distance(for: units, from: continuing ? packet : nil, elapsed: gap, wheel: transfer, pointsPerLine: scale, minimumLines: minimum)
            case (_, .thumb(let curve, let initial)): (try (steps * (interval > .zero ? curve.gain(at: abs(steps) / (interval / .seconds(1)), scale: 1) : initial)).finite, .zero)
            }
        subdivision = next
        self.direction = direction
        accumulated = output.elapsed
        return (steps, output.points)
    }

    public mutating func cancel() {
        subdivision.reset()
        history = WheelHistory(span: history.span)
        packet = nil
        direction = nil
        accumulated = .zero
    }

    private static func interval(_ elapsed: Duration?, after prior: Duration?) throws(PointerError) -> Duration? {
        switch (elapsed, prior) {
        case (let elapsed?, let prior?):
            let sum = elapsed.attoseconds.addingReportingOverflow(prior.attoseconds)
            try PointerError.require(!sum.overflow, .unsupportedDomain)
            return Duration(attoseconds: sum.partialValue)
        default: return nil
        }
    }

    private mutating func distance(
        for units: Int128, from active: Packet?, elapsed: Duration?, wheel: WheelTransfer, pointsPerLine: Double, minimumLines: Double
    ) throws(PointerError) -> (points: Double, elapsed: Duration?) {
        let magnitude = abs(units)
        switch active {
        case let prior? where magnitude <= prior.remaining:
            let division = try prior.taking(magnitude)
            packet = division.rest
            return (division.distance, elapsed)
        default:
            let denominator = Int128(subdivision.countsPerTurn)
            let fresh = magnitude - (active?.remaining ?? 0)
            let count = (fresh - 1) / denominator + 1
            let sample = try history.receiving(Double(units < 0 ? -count : count), elapsed: elapsed, curve: wheel)
            let distance = try sample.output.distance(pointsPerLine: pointsPerLine, minimumLines: minimumLines).travel
            let next = Packet(units: count * denominator, points: distance)
            let division = try next.taking(fresh, carrying: active.map { $0.points - $0.delivered } ?? 0)
            packet = division.rest
            history = sample.history
            return (division.distance, .zero)
        }
    }
}
