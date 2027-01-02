internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct WheelSubdivision: Equatable, Sendable {
    public enum Delivery: Equatable, Sendable {
        case eachCount
        case wholeSteps
    }

    private static let slowestReference = 0.6

    public let stepsPerTurn: Int
    public let countsPerTurn: Int
    public let delivery: Delivery
    private var remainder: Int128 = 0

    public init(stepsPerTurn: Int, countsPerTurn: Int, delivery: Delivery) throws(PointerError) {
        try Range.positive.check(Double(stepsPerTurn), Double(countsPerTurn))
        (self.stepsPerTurn, self.countsPerTurn, self.delivery) = (stepsPerTurn, countsPerTurn, delivery)
    }

    private var incrementsPerTurn: Int { delivery == .eachCount ? countsPerTurn : stepsPerTurn }
    public var stepsPerIncrement: Double { Double(stepsPerTurn) / Double(incrementsPerTurn) }
    public var countsPerStep: Double { Double(countsPerTurn) / Double(stepsPerTurn) }
    public var referenceSpeed: Double { max(Self.slowestReference, WheelTransfer.Timing().onsetRate * stepsPerIncrement / 2) }

    public func suggestion(
        near distance: Double, multipleOf base: Int, within limits: ClosedRange<Double> = Double.leastNonzeroMagnitude...Double.greatestFiniteMagnitude
    ) throws(PointerError) -> Double? {
        try Range.positive.check(distance, Double(base))
        let units = incrementsPerTurn / Self.commonDivisor(incrementsPerTurn, stepsPerTurn)
        let interval = Double(Int128(base) * Int128(units / Self.commonDivisor(units, base)))
        let (first, last) = (max(1, (limits.lowerBound / interval).rounded(.up)), (limits.upperBound / interval).rounded(.down))
        return first <= last ? (first...last).clamping((distance / interval).rounded()) * interval : nil
    }

    func dividing(_ count: Int64) -> (subdivision: Self, steps: Double, units: Int128) {
        let numerator = remainder + Int128(count) * Int128(stepsPerTurn)
        switch delivery {
        case .eachCount: return (self, Double(numerator) / Double(countsPerTurn), numerator)
        case .wholeSteps:
            let (quotient, rest) = numerator.quotientAndRemainder(dividingBy: Int128(countsPerTurn))
            var next = self
            next.remainder = rest
            return (next, Double(quotient), numerator - rest)
        }
    }

    mutating func reset() { remainder = 0 }

    private static func commonDivisor(_ left: Int, _ right: Int) -> Int { right == 0 ? left : commonDivisor(right, left % right) }
}

public struct WheelMotion: Equatable, Sendable {
    public enum Response: Equatable, Sendable {
        case system(WheelTransfer, pointsPerLine: Double, minimumLines: Double)
        case curve(ParametricCurve, reference: Double)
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

    public let gap: Duration
    private let response: Response
    private let initial: Double
    private var subdivision: WheelSubdivision
    private var history: WheelHistory
    private var packet: Packet?
    private var direction: FloatingPointSign?
    private var accumulated: Duration? = .zero

    public init(_ subdivision: WheelSubdivision, _ response: Response, span: Duration? = nil) throws(PointerError) {
        let timing: WheelTransfer.Timing
        switch response {
        case .system(let transfer, let pointsPerLine, let minimumLines):
            timing = transfer.timing
            try Range.positive.check(pointsPerLine)
            try Range.nonnegative.check(minimumLines)
            initial = 0
        case .curve(let parameters, let reference):
            timing = .init()
            initial = try CurveCalibration(thumbReference: reference).value(at: 0, using: parameters)
        }
        (self.subdivision, self.response) = (subdivision, response)
        gap = timing.gap
        history = WheelHistory(span: span ?? timing.span, capacity: timing.capacity)
    }

    public mutating func receive(_ count: Int64, elapsed: Duration?) throws(PointerError) -> (steps: Double, points: Double) {
        let elapsed = try elapsed?.forward
        try PointerError.require(count == 0 || elapsed != nil || direction == nil, .missingInterval)
        return try count == 0 ? (0, 0) : turned(by: count, elapsed: elapsed)
    }

    private mutating func turned(by count: Int64, elapsed: Duration?) throws(PointerError) -> (steps: Double, points: Double) {
        let direction: FloatingPointSign = count < 0 ? .minus : .plus
        let continuing = subdivision.delivery == .wholeSteps || direction == self.direction
        let gap = try Self.interval(elapsed, after: continuing ? accumulated : .zero)
        let (next, steps, units) = subdivision.dividing(count)
        let interval = gap ?? .zero
        let output: (points: Double, elapsed: Duration?) =
            switch (units, response) {
            case (0, _): (0, gap)
            case (_, .system(let transfer, let scale, let minimum)):
                try distance(for: units, from: continuing ? packet : nil, elapsed: gap, wheel: transfer, pointsPerLine: scale, minimumLines: minimum)
            case (_, .curve(let parameters, _)):
                (try (steps * (interval > .zero ? AccelerationCurve.parametric(parameters).gain(at: abs(steps) / (interval / .seconds(1)), scale: 1) : initial)).finite, .zero)
            }
        subdivision = next
        self.direction = direction
        accumulated = output.elapsed
        return (steps, output.points)
    }

    public mutating func cancel() {
        subdivision.reset()
        history = WheelHistory(span: history.span, capacity: history.capacity)
        packet = nil
        direction = nil
        accumulated = .zero
    }

    private static func interval(_ elapsed: Duration?, after prior: Duration?) throws(PointerError) -> Duration? {
        let sum = elapsed.flatMap { elapsed in prior.map { prior in elapsed.attoseconds.addingReportingOverflow(prior.attoseconds) } }
        try PointerError.require(sum?.overflow != true, .unsupportedDomain)
        return sum.map { sum in Duration(attoseconds: sum.partialValue) }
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
