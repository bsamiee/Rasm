internal import Algorithms
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct CurveCalibration: Sendable {
    public enum Rise: Int, CaseIterable, Sendable {
        case parabolic = 1
        case cubic = 2
        case quartic = 3
    }

    @MemberwiseInit(.public) public struct Request: Equatable, Sendable {
        public var low: Double
        public var ratio: Double
        public var knee: Double
        public var rise: Rise
        public var rollOff: Double?
    }

    public enum Edit: Equatable, Sendable {
        case low(Double)
        case ratio(Double)
        case knee(at: Double, value: Double? = nil)
        case rise(Rise)
        case rollOff(Double?)
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Limits: Equatable, Sendable {
        public var low: ClosedRange<Double>?
        public var ratio: ClosedRange<Double>?
        public var knee: ClosedRange<Double>?
        public var rollOff: ClosedRange<Double>?
        public var linear: ClosedRange<Double> = 0...32_767
        public var power: ClosedRange<Double> = 0...32_767
        public var kneeSeparation: Double = 1
        public var rollOffSeparation: Double = 1
    }

    public struct Reading: Equatable, Sendable {
        public let low: Double
        public let ratio: Double?
        public let knee: Double?
        public let rise: Rise?
        public let rollOff: Double?
        public let limitingGain: Double?
    }

    public struct Projection: Equatable, Sendable {
        public let requested: Request
        public let accepted: Request
        public let limits: Limits
        public let parameters: ParametricCurve
        fileprivate let balanced: ParametricCurve

        public func encoded() throws(PointerError) -> ParametricCurve { try balanced.encoded() }
    }

    private enum Input: Sendable {
        case proportional(Double, countSpeed: Double?)
        case notches(WheelTransfer)
    }

    private static let magnitudes = Double.leastNonzeroMagnitude...Double.greatestFiniteMagnitude

    private let input: Input
    private let speeds: ClosedRange<Double>
    private let scale: Double
    private let limits: Limits

    private init(_ input: Input, from slow: Double, through fast: Double = .greatestFiniteMagnitude, scale: Double, limits: Limits) throws(PointerError) {
        try Range.positive.check(slow, scale)
        try (1..<Double.infinity).check(limits.kneeSeparation, limits.rollOffSeparation)
        (self.input, self.speeds, self.scale, self.limits) = (input, slow...max(slow, fast), scale, limits)
    }

    public init(tracking sensor: PointerCalibration, through transfer: PointerTransfer, limits: Limits = Limits()) throws(PointerError) {
        let countSpeed = try sensor.countSpeed
        let correction = try transfer.correction(over: sensor.reportRate.map { rate in 1 / rate })
        try self.init(
            .proportional(transfer.input(for: 1, correction: correction) / countSpeed, countSpeed: countSpeed), from: countSpeed,
            scale: PointerError.require(sensor.gain(pointsPerCount: PointerTransfer.pointRate / transfer.resolution), or: .missingDensity), limits: limits)
    }

    public init(scroll sensor: PointerCalibration, through transfer: WheelTransfer, pointsPerLine: Double, slow: Double? = nil, limits: Limits = Limits()) throws(PointerError) {
        let countSpeed = try sensor.countSpeed
        let input = try transfer.input(milliseconds: 1_000 / PointerError.require(sensor.reportRate, or: .missingInterval), magnitude: 1) * transfer.inputScale
        try self.init(
            .proportional(input / countSpeed, countSpeed: nil), from: slow ?? countSpeed,
            scale: PointerError.require(sensor.gain(pointsPerCount: pointsPerLine * transfer.linesPerInput), or: .missingDensity), limits: limits)
    }

    public init(wheel transfer: WheelTransfer, pointsPerLine: Double, limits: Limits = Limits()) throws(PointerError) {
        let slow = max(1, transfer.rateMultiplier) * (Duration.seconds(1) / WheelTransfer.gapLimit)
        try self.init(.notches(transfer), from: slow, through: 1_000 * transfer.rateMultiplier, scale: pointsPerLine * transfer.linesPerInput, limits: limits)
    }

    public init(thumbReference: Double, limits: Limits = Limits()) throws(PointerError) { try self.init(.proportional(1, countSpeed: nil), from: thumbReference, scale: 1, limits: limits) }

    // --- [READINGS]

    public func value(at speed: Double, using parameters: ParametricCurve) throws(PointerError) -> Double {
        try Range.nonnegative.check(speed)
        return try response(.parametric(parameters), [(standard(speed == 0 ? speeds.lowerBound : speed), 1)]).finite
    }

    public func reading(of parameters: ParametricCurve, reference: Double? = nil) throws(PointerError) -> Reading {
        let curve = AccelerationCurve.parametric(parameters)
        let (knee, rollOff) = (parameters.transition(.knee), parameters.transition(.rollOff))
        let low = try response(curve, samples(at: speeds.lowerBound)).finite
        let high: [(input: Double, share: Double)]? = reference.map(samples(at:)) ?? knee.map { knee in [(knee, 1)] }
        let rises = Rise.allCases.filter { rise in parameters.terms[rise.rawValue] != 0 }
        return Reading(
            low: low, ratio: try high.map { samples throws(PointerError) in try response(curve, samples).finite / low }, knee: knee.map(speed(for:)), rise: rises.count == 1 ? rises.first : nil,
            rollOff: rollOff.map(speed(for:)), limitingGain: curve.tangentSlope.map { slope in scale * slope })
    }

    private func standard(_ speed: Double) -> Double {
        switch input {
        case .proportional(let factor, _): speed * factor
        case .notches(let transfer): transfer.input(milliseconds: 1_000 / speed, magnitude: 1) * transfer.inputScale
        }
    }

    private func speed(for standard: Double) -> Double {
        switch input {
        case .proportional(let factor, _): standard / factor
        case .notches: speeds.solution(for: standard, of: self.standard)
        }
    }

    private func samples(at speed: Double) -> [(input: Double, share: Double)] {
        switch input {
        case .proportional(_, let countSpeed?): PointerTransfer.wholeReports(speed / countSpeed).map { count, share in (standard(count * countSpeed), share) }
        case .proportional(_, nil), .notches: [(standard(speed), 1)]
        }
    }

    private func response(_ curve: AccelerationCurve, _ samples: [(input: Double, share: Double)]) -> Double {
        scale * samples.reduce(0) { sum, sample in sum + sample.share * curve(sample.input) / sample.input }
    }

    // --- [PROJECTION]

    public func projecting(_ edit: Edit, from original: Request) throws(PointerError) -> Projection {
        var requested = original
        var ordinate: Double?
        switch edit {
        case .low(let low): requested.low = low
        case .ratio(let ratio): requested.ratio = ratio
        case .knee(let speed, let value): (requested.knee, ordinate) = (speed, value)
        case .rise(let rise): requested.rise = rise
        case .rollOff(let speed): requested.rollOff = speed
        }
        try Range.finite.check(requested.low, requested.ratio, requested.knee, requested.rollOff, ordinate)
        let ceiling = original.rollOff == requested.rollOff ? requested.rollOff.map { speed in (speed / limits.rollOffSeparation).nextDown } : nil
        let nearest = (speeds.lowerBound * limits.kneeSeparation).nextUp
        let knees = try (nearest...max(nearest, min(speeds.upperBound, ceiling ?? .infinity))).intersection(limits.knee)
        let knee = knees.clamping(requested.knee)
        let earliest = (knee * limits.rollOffSeparation).nextUp
        let rollOffs = try (earliest...max(earliest, speeds.upperBound)).intersection(limits.rollOff)
        let rollOff = requested.rollOff.map(rollOffs.clamping)
        let terms = SIMD8<Double>(0, 0, 0, 0, standard(knee), rollOff.map(standard) ?? 0, 0, 0)
        let solution = try solving(terms, rise: requested.rise, low: requested.low, at: [(standard(knee), 1)]) { low in ordinate.map { value in value / low } ?? requested.ratio }
        var attainable = limits
        (attainable.low, attainable.ratio, attainable.knee, attainable.rollOff) = (solution.lows, solution.ratios, knees, rollOffs)
        requested.ratio = ordinate.map { value in value / solution.low } ?? requested.ratio
        return Projection(
            requested: requested, accepted: Request(low: solution.low, ratio: solution.ratio, knee: knee, rise: requested.rise, rollOff: rollOff), limits: attainable, parameters: solution.parameters,
            balanced: solution.balanced)
    }

    public func projecting(_ edit: Edit, from curve: ParametricCurve, reference: Double) throws(PointerError) -> (parameters: ParametricCurve, reading: Reading) {
        try PointerError.require(reference > speeds.lowerBound, .singular)
        let (slow, prior) = try (standard(speeds.lowerBound), reading(of: curve, reference: reference))
        let solve = { (low: Double, ratio: Double) throws(PointerError) -> ParametricCurve in
            try Range.finite.check(low, ratio)
            return try solving(curve.terms, rise: .parabolic, low: low, at: samples(at: reference)) { _ in ratio }.parameters
        }
        let parameters =
            switch edit {
            case .low(let low): try solve(low, prior.ratio ?? 1)
            case .ratio(let ratio): try solve(prior.low, ratio)
            case .knee(let speed, nil): try curve.replacing(.knee, with: min(max(standard(speed), slow), curve.transition(.rollOff) ?? .infinity))
            case .rollOff(let speed): try curve.replacing(.rollOff, with: speed.map { speed in max(standard(speed), slow, curve[.knee]) } ?? 0)
            case .knee, .rise: throw .unsupportedDomain
            }
        return (parameters, try reading(of: parameters, reference: reference))
    }

    private func solving(
        _ fixed: SIMD8<Double>, rise: Rise, low requested: Double, at reference: [(input: Double, share: Double)], ratio: (_ low: Double) -> Double
    ) throws(PointerError) -> (parameters: ParametricCurve, balanced: ParametricCurve, low: Double, ratio: Double, lows: ClosedRange<Double>, ratios: ClosedRange<Double>) {
        let slow = samples(at: speeds.lowerBound)
        let rollOff = fixed[ParametricCurve.Term.rollOff.rawValue]
        try PointerError.require(rollOff == 0 || rollOff >= slow[0].input, .infeasible)
        let terms = { (linear: Double, power: Double) -> SIMD8<Double> in
            var terms = fixed
            terms[ParametricCurve.Term.linear.rawValue] = linear
            terms[rise.rawValue] = Double(signOf: fixed[rise.rawValue], magnitudeOf: power)
            return terms
        }
        let base = { (power: Double) in response(AccelerationCurve(terms(0, power)), slow) }
        let linears = limits.linear
        let powers = try (0...Double.greatestFiniteMagnitude).intersection(limits.power)
        let (lowest, highest) = try ((base(powers.lowerBound) + scale * linears.lowerBound).finite, (base(powers.upperBound) + scale * linears.upperBound).finite)
        let lows = try Self.magnitudes.intersection(lowest...highest).intersection(limits.low)
        let low = lows.clamping(requested)
        let least = powers.solution(for: low - scale * linears.upperBound, of: base)
        let most = max(least, powers.solution(for: low - scale * linears.lowerBound, of: base))
        let balancing = { (power: Double) in terms(linears.clamping((low - base(power)) / scale), power) }
        let ratios = { (power: Double) in response(AccelerationCurve(balancing(power)), reference) / low }
        let (flattest, steepest) = try (ratios(least).finite, ratios(most).finite)
        let reachable = try (flattest...max(flattest, steepest)).intersection(limits.ratio)
        let accepted = reachable.clamping(ratio(low))
        let power = (least...most).solution(for: accepted, of: ratios)
        let word = (power * Double.fixedPointScale).rounded(.toNearestOrAwayFromZero) / Double.fixedPointScale
        return try (ParametricCurve(balancing(power)), ParametricCurve(balancing(word)), low, accepted, lows, reachable)
    }

    // --- [FITTING]

    public func fitting(
        low: Double, samples: [(speed: Double, value: Double, weight: Double)], knees: [Double], rises: [Rise] = Rise.allCases
    ) throws(PointerError) -> (projection: Projection, squaredError: Double, maximumError: Double) {
        try Range.positive.check(low)
        let fits = try product(knees, rises).map { knee, rise throws(PointerError) in
            var terms = SIMD8<Double>.zero
            (terms[rise.rawValue], terms[ParametricCurve.Term.knee.rawValue]) = (1, standard(knee))
            let curve = AccelerationCurve(terms)
            let base = response(curve, self.samples(at: speeds.lowerBound))
            let rows = samples.map { speed, value, weight in (basis: response(curve, self.samples(at: speed)) - base, excess: value - low, weight: weight) }
            let square = rows.reduce(0) { sum, row in sum + row.weight * row.basis * row.basis }
            let curvature = max(0, rows.reduce(0) { sum, row in sum + row.weight * row.basis * row.excess } / square)
            let ratio = 1 + curvature * (response(curve, [(standard(knee), 1)]) - base) / low
            let projection = try projecting(.ratio(ratio), from: Request(low: low, ratio: ratio, knee: knee, rise: rise, rollOff: nil))
            let fitted = AccelerationCurve.parametric(projection.parameters)
            let errors = samples.map { speed, value, weight in (magnitude: abs(response(fitted, self.samples(at: speed)) - value), weight: weight) }
            let squaredError = square > 0 ? errors.reduce(0) { sum, error in sum + error.weight * error.magnitude * error.magnitude } : .infinity
            return (projection: projection, squaredError: squaredError, maximumError: errors.map { error in error.magnitude }.max() ?? 0)
        }
        return try PointerError.require(fits.filter { fit in fit.squaredError.isFinite }.min { left, right in left.squaredError < right.squaredError }, or: .singular)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ClosedRange<Double> {
    fileprivate func intersection(_ other: Self?) throws(PointerError) -> Self {
        let other = other ?? self
        return try PointerError.require(overlaps(other) ? clamped(to: other) : nil, or: .infeasible)
    }

    fileprivate func solution(for target: Double, of value: (Double) -> Double) -> Double {
        let patterns = lowerBound.bitPattern..<upperBound.bitPattern
        return Double(bitPattern: patterns.partitioningIndex { pattern in value(Double(bitPattern: pattern)) >= target })
    }
}
