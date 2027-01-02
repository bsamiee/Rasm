internal import Algorithms
internal import Darwin
internal import Encoding
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

public struct CurveCalibration: Sendable {
    public enum Rise: Int, CaseIterable, Codable, Equatable, Sendable {
        case parabolic = 1
        case cubic
        case quartic

        fileprivate func terms(linear: Double, power: Double, knee: Double, rollOff: Double = 0) -> SIMD8<Double> {
            var terms = SIMD8<Double>(linear, 0, 0, 0, knee, rollOff, 0, 0)
            terms[rawValue] = power
            return terms
        }

        fileprivate func coefficient(_ power: Double) -> Double { power * basis(at: power) }

        fileprivate func power(_ coefficient: Double) -> Double {
            switch self {
            case .parabolic: coefficient.squareRoot()
            case .cubic: cbrt(coefficient)
            case .quartic: coefficient.squareRoot().squareRoot()
            }
        }

        fileprivate func basis(at input: Double) -> Double {
            switch self {
            case .parabolic: input
            case .cubic: input * input
            case .quartic: input * input * input
            }
        }

        fileprivate func difference(from start: Double, to end: Double) -> Double {
            let factor =
                switch self {
                case .parabolic: 1.0
                case .cubic: start + end
                case .quartic: start * start + start * end + end * end
                }
            return (end - start) * factor
        }
    }

    @MemberwiseInit(.public) public struct Request: Codable, Equatable, Sendable {
        public var low: Double
        public var ratio: Double
        public var knee: Double
        public var rise: Rise
        public var rollOff: Double?

        public init?(low: Double, bendingWithin speeds: SpeedDistribution, at share: Double = SpeedDistribution.travelShares.lowerBound, rise: Rise = .quartic) {
            switch speeds.quantile(share) {
            case let knee?: self.init(low: low, ratio: 1, knee: knee, rise: rise, rollOff: nil)
            case nil: return nil
            }
        }

        fileprivate func applying(_ edit: Edit) -> (request: Self, ordinate: Double?) {
            switch edit {
            case .low(let low): (Self(low: low, ratio: ratio, knee: knee, rise: rise, rollOff: rollOff), nil)
            case .ratio(let ratio): (Self(low: low, ratio: ratio, knee: knee, rise: rise, rollOff: rollOff), nil)
            case .knee(let knee, let value): (Self(low: low, ratio: ratio, knee: knee, rise: rise, rollOff: rollOff), value)
            case .rise(let rise): (Self(low: low, ratio: ratio, knee: knee, rise: rise, rollOff: rollOff), nil)
            case .rollOff(let rollOff): (Self(low: low, ratio: ratio, knee: knee, rise: rise, rollOff: rollOff), nil)
            }
        }

        public init(from decoder: any Decoder) throws(any Error) {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            try self.init(
                low: fields.decode(forKey: .low), ratio: fields.decode(forKey: .ratio), knee: fields.decode(forKey: .knee), rise: fields.decode(forKey: .rise),
                rollOff: fields.decodeIfPresent(Double.self, forKey: .rollOff))
            try Range.finite.check(low, ratio, knee, rollOff)
        }
    }

    public enum Edit: Equatable, Sendable {
        case low(Double)
        case ratio(Double)
        case knee(at: Double, value: Double? = nil)
        case rise(Rise)
        case rollOff(Double?)
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Limits: Equatable, Sendable {
        public static let mouse = Self(low: 0.5...32, ratio: 1...8, knee: 0.5...64, rollOff: 1...64, rollOffSeparation: 1.02)
        public static let trackpad = Self(low: 0.25...4, ratio: 1...16, knee: 1...64)

        public static func wheel(along axis: WheelEvent.Axis, pointsPerLine: Double) -> Self {
            let lines: Double = axis == .horizontal ? 1_000 : 400
            return Self(low: pointsPerLine...(lines * pointsPerLine), ratio: 1...16, knee: 1...400, rollOff: 8...400, rollOffSeparation: 1.02)
        }

        public var low: ClosedRange<Double>?
        public var ratio: ClosedRange<Double>?
        public var knee: ClosedRange<Double>?
        public var rollOff: ClosedRange<Double>?
        public var linear: ClosedRange<Double> = 0...Double.fixedPointRange.upperBound
        public var power: ClosedRange<Double> = 0...Double.fixedPointRange.upperBound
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
        fileprivate let base: Double
        fileprivate let gain: Double

        public func encoded() throws(PointerError) -> ParametricCurve {
            let rise = accepted.rise
            let exact = parameters.gains[rise.rawValue]
            let nearest = exact.fixedPoint()
            let power = limits.linear.upperBound.addingProduct(base, rise.coefficient(nearest)) > 0 ? nearest : exact.fixedPoint(.up)
            let coefficient = rise.coefficient(power)
            let first = (-base * coefficient).nextUp.fixedPoint(.up)
            let balanced = gain.addingProduct(-base, coefficient).fixedPoint()
            let linear = limits.linear.clamping(max(first, balanced))
            try PointerError.require(linear.addingProduct(base, coefficient) > 0, .infeasible)
            var terms = parameters.terms
            terms[ParametricCurve.Term.linear.rawValue] = linear
            terms[rise.rawValue] = power
            return try ParametricCurve(terms).encoded()
        }
    }

    private enum Input: Sendable {
        case tracking(PointerTransfer, correction: Double)
        case proportional(Double)
        case notches(WheelTransfer)
    }

    private static let millisecondsPerSecond: Double = Duration.seconds(1) / .milliseconds(1)
    private static let magnitudes = Double.leastNonzeroMagnitude...Double.greatestFiniteMagnitude

    private let input: Input
    private let speeds: ClosedRange<Double>
    private let scale: Double
    private let limits: Limits

    public var slow: Double { speeds.lowerBound }

    public init(tracking sensor: PointerCalibration, through transfer: PointerTransfer, limits: Limits = Limits()) throws(PointerError) {
        let countSpeed = try sensor.countSpeed
        let correction = try transfer.correction(over: sensor.reportRate.map { rate in 1 / rate })
        try self.init(
            .tracking(transfer, correction: correction), from: countSpeed, scale: PointerError.require(sensor.gain(pointsPerCount: transfer.pointsPerCount), or: .missingDensity), limits: limits)
    }

    public init(scroll sensor: PointerCalibration, through transfer: WheelTransfer, pointsPerLine: Double, slow: Double? = nil, limits: Limits = Limits()) throws(PointerError) {
        let countSpeed = try sensor.countSpeed
        let input = try transfer.input(milliseconds: Self.millisecondsPerSecond / PointerError.require(sensor.reportRate, or: .missingInterval), magnitude: 1) * transfer.inputScale
        try self.init(
            .proportional(input / countSpeed), from: slow ?? countSpeed, scale: PointerError.require(sensor.gain(pointsPerCount: pointsPerLine * transfer.linesPerInput), or: .missingDensity),
            limits: limits)
    }

    public init(wheel transfer: WheelTransfer, pointsPerLine: Double, limits: Limits = Limits()) throws(PointerError) {
        let slow = max(1, transfer.rateMultiplier) * transfer.timing.onsetRate
        try self.init(.notches(transfer), from: slow, through: Self.millisecondsPerSecond * transfer.rateMultiplier, scale: pointsPerLine * transfer.linesPerInput, limits: limits)
    }

    public init(thumbReference: Double, limits: Limits = Limits()) throws(PointerError) { try self.init(.proportional(1), from: thumbReference, scale: 1, limits: limits) }

    private init(_ input: Input, from slow: Double, through fast: Double = .greatestFiniteMagnitude, scale: Double, limits: Limits) throws(PointerError) {
        try Range.positive.check(slow, fast, scale)
        try PointerError.require(slow <= fast, .infeasible)
        try (1..<Double.infinity).check(limits.kneeSeparation, limits.rollOffSeparation)
        let linear = try PointerError.require(ClosedRange.grid(from: limits.linear.lowerBound, through: limits.linear.upperBound), or: .infeasible)
        let power = try PointerError.require(ClosedRange.grid(from: max(0, limits.power.lowerBound), through: limits.power.upperBound), or: .infeasible)
        self.limits = Limits(
            low: limits.low, ratio: limits.ratio, knee: limits.knee, rollOff: limits.rollOff, linear: linear, power: power, kneeSeparation: limits.kneeSeparation,
            rollOffSeparation: limits.rollOffSeparation)
        (self.input, self.speeds, self.scale) = (input, slow...fast, scale)
        try Range.positive.check(standard(slow))
    }

    // --- [READINGS]

    public func value(at speed: Double, using parameters: ParametricCurve) throws(PointerError) -> Double {
        try Range.nonnegative.check(speed)
        let input = try standard(speed == 0 ? slow : speed).finite
        return try AccelerationCurve.parametric(parameters).gain(at: input, scale: scale).finite
    }

    public func reading(of parameters: ParametricCurve, reference: Double? = nil) throws(PointerError) -> Reading {
        try Range.positive.check(reference)
        let curve = AccelerationCurve.parametric(parameters)
        let (knee, rollOff) = (parameters.transition(.knee), parameters.transition(.rollOff))
        let low = curve.gain(at: standard(slow), scale: 1)
        let high = try reference.map(reports(at:))?.gains(using: curve, scale: 1).average ?? knee.map { curve.gain(at: $0, scale: 1) }
        let rises = Rise.allCases.filter { rise in parameters.gains[rise.rawValue] != 0 }
        return Reading(
            low: try (scale * low).finite, ratio: try high.map { value throws(PointerError) in try (value / low).finite }, knee: try knee.map(speed(for:)), rise: rises.count == 1 ? rises.first : nil,
            rollOff: try rollOff.map(speed(for:)), limitingGain: try curve.tangentSlope.map { slope throws(PointerError) in try (scale * slope).finite })
    }

    private func standard(_ speed: Double) -> Double {
        switch input {
        case .tracking(let transfer, let correction): transfer.input(for: speed / slow, correction: correction)
        case .proportional(let factor): speed * factor
        case .notches(let transfer): transfer.input(milliseconds: Self.millisecondsPerSecond / speed, magnitude: 1) * transfer.inputScale
        }
    }

    private func speed(for standard: Double) throws(PointerError) -> Double {
        switch input {
        case .tracking(let transfer, let correction):
            let counts = standard.scaled(by: transfer.resolution, dividedBy: transfer.scale.frameRate)
            return try counts.scaled(by: slow, dividedBy: correction).finite
        case .proportional(let factor): return try (standard / factor).finite
        case .notches:
            try PointerError.require(standard >= self.standard(slow) && standard <= self.standard(speeds.upperBound), .infeasible)
            let patterns = slow.bitPattern..<speeds.upperBound.bitPattern
            return Double(bitPattern: patterns.partitioningIndex { pattern in self.standard(Double(bitPattern: pattern)) >= standard })
        }
    }

    private func reports(at speed: Double) throws(PointerError) -> PointerTransfer.Reports {
        switch input {
        case .tracking(let transfer, let correction): try transfer.reports(for: PointerCalibration.counts(at: speed, unit: slow), correction: correction)
        case .proportional, .notches: try .init(input: standard(speed))
        }
    }

    // --- [PROJECTION]

    public func projecting(_ edit: Edit, from original: Request) throws(PointerError) -> Projection {
        let (requested, ordinate) = original.applying(edit)
        try Range.finite.check(requested.low, requested.ratio, requested.knee, requested.rollOff, ordinate)
        let knees = try kneeRange()
        let constrained =
            switch (edit, requested.rollOff) {
            case (.rollOff, _), (_, nil): knees
            case (_, let end?): try kneeRange(before: PointerError.require(rollOffRange(after: knees.lowerBound), or: .infeasible).clamping(end))
            }
        return try projection(for: requested, knee: constrained.clamping(requested.knee), knees: knees) { low in ordinate.map { $0 / low } ?? requested.ratio }
    }

    public func delivered(by request: Request) throws(PointerError) -> (curve: ParametricCurve, request: Request, limitingGain: Double?) {
        let curve = try projecting(.low(request.low), from: request).encoded()
        let reading = try reading(of: curve)
        let measured = Request(low: reading.low, ratio: reading.ratio ?? 1, knee: reading.knee ?? request.knee, rise: reading.rise ?? request.rise, rollOff: reading.rollOff)
        return (curve, measured, reading.limitingGain)
    }

    public func applying(_ edit: Edit, to request: Request) throws(PointerError) -> Request {
        let accepted = try projecting(edit, from: request).accepted
        let taken: Edit =
            switch edit {
            case .low: .low(accepted.low)
            case .ratio: .ratio(accepted.ratio)
            case .knee: .knee(at: accepted.knee)
            case .rise: .rise(accepted.rise)
            case .rollOff: .rollOff(accepted.rollOff)
            }
        return request.applying(taken).request
    }

    private func kneeRange(before rollOff: Double? = nil) throws(PointerError) -> ClosedRange<Double> {
        let ceiling = try rollOff.map { end throws(PointerError) in
            let input = standard(end)
            let root = input.fixedPoint()
            let earliest = try root < input ? speed(for: root) : end
            return min(root, standard(earliest / limits.rollOffSeparation))
        }
        return try PointerError.require(transitions(in: limits.knee, above: standard(slow * limits.kneeSeparation), below: ceiling ?? .infinity), or: .infeasible)
    }

    private func rollOffRange(after knee: Double) throws(PointerError) -> ClosedRange<Double>? {
        let input = standard(knee)
        let bend = input.fixedPoint()
        let latest = try bend > input ? speed(for: bend) : knee
        let floor = max(bend, standard(latest * limits.rollOffSeparation))
        return try transitions(in: limits.rollOff, above: floor)
    }

    private func transitions(in range: ClosedRange<Double>?, above lower: Double, below upper: Double = .infinity) throws(PointerError) -> ClosedRange<Double>? {
        try speeds.overlap(range).flatMap { bounds throws(PointerError) in
            let first = max(standard(bounds.lowerBound), lower.nextUp)
            let last = min(standard(bounds.upperBound), upper.nextDown)
            return try ClosedRange.grid(from: first, through: last).map { inputs throws(PointerError) in
                try bounds.clamping(speed(for: inputs.lowerBound))...bounds.clamping(speed(for: inputs.upperBound))
            }
        }
    }

    private func projection(for request: Request, knee: Double, knees: ClosedRange<Double>, ratio: (_ low: Double) throws(PointerError) -> Double) throws(PointerError) -> Projection {
        let rollOffs = try rollOffRange(after: knee)
        let rollOff = try request.rollOff.map { speed throws(PointerError) in try PointerError.require(rollOffs?.clamping(speed), or: .infeasible) }
        let rise = request.rise
        let (start, bend) = (standard(slow), standard(knee))
        let base = rise.basis(at: start)
        let delta = rise.difference(from: start, to: bend)
        try PointerError.require(delta > 0 && delta.isFinite, .singular)
        let ratios = try (1...Double.greatestFiniteMagnitude).intersection(limits.ratio)
        let step = 1 / Double.fixedPointScale
        let positive = step...Double.fixedPointRange.upperBound
        let pure = 1 + delta / base
        let needsLinear = limits.power.upperBound == 0 || pure > ratios.upperBound
        let linears = try limits.linear.intersection(needsLinear ? positive : nil)
        let needsPower = ratios.lowerBound > 1 || linears.upperBound <= 0
        let requiredPower: ClosedRange<Double>? = ratios.upperBound == 1 ? 0...0 : needsPower ? positive : nil
        let powers = try limits.power.intersection(requiredPower)
        let coefficients = rise.coefficient(powers.lowerBound)...rise.coefficient(powers.upperBound)
        let first = linears.lowerBound == 0 && powers.lowerBound == 0 ? min(step, base * rise.coefficient(step)) : 0
        let minimum = max(first, linears.lowerBound.addingProduct(base, coefficients.lowerBound))
        let maximum = linears.upperBound.addingProduct(base, coefficients.upperBound)
        try PointerError.require(minimum <= maximum, .infeasible)
        let (least, most) = (ratios.lowerBound - 1, ratios.upperBound - 1)
        let gains = try (minimum...maximum).intersection(Self.magnitudes).requiring(most, atLeast: delta * coefficients.lowerBound).requiring(-least, atLeast: -delta * coefficients.upperBound)
            .requiring(ratios.lowerBound == pure ? 0 : delta - base * least, atLeast: delta * linears.lowerBound).requiring(
                ratios.upperBound == pure ? 0 : base * most - delta, atLeast: -delta * linears.upperBound)
        let available = try (scale * gains.lowerBound...scale * gains.upperBound).intersection(Self.magnitudes).intersection(limits.low)
        let proposed = available.clamping(request.low)
        let desired = try ratio(proposed).finite
        let flat = desired <= 1 && ratios.contains(1) && powers.contains(0)
        let floor = scale * step
        let maximumPowerGain = scale * (base * coefficients.upperBound)
        let needsWord = linears.contains(step) && (flat || proposed < floor && proposed > maximumPowerGain)
        let attainableLow = available.upperBound >= floor ? floor...Double.infinity : 0...maximumPowerGain
        let lows = try available.intersection(needsWord ? attainableLow : nil)
        let low = lows.clamping(request.low)
        let gain = gains.clamping(low / scale)
        let usable: ClosedRange<Double> = gain < step && linears.lowerBound == 0 ? 0...0 : linears
        let lower = base > 0 ? coefficients.clamping((gain - usable.upperBound) / base) : coefficients.lowerBound
        let upper = base > 0 ? coefficients.clamping((gain - usable.lowerBound) / base) : coefficients.upperBound
        func attainableRatio(_ coefficient: Double) -> Double { ratios.clamping(1 + delta.scaled(by: coefficient, dividedBy: gain)) }
        let reachable = attainableRatio(lower)...attainableRatio(upper)
        let wanted = try low == proposed ? desired : ratio(low).finite
        let accepted = Request(low: low, ratio: reachable.clamping(wanted), knee: knee, rise: rise, rollOff: rollOff)
        let increase = accepted.ratio - 1
        let coefficient = (lower...upper).clamping(increase.scaled(by: gain, dividedBy: delta))
        let exact = powers.clamping(rise.power(coefficient))
        let linear = usable.clamping(gain.addingProduct(-base, rise.coefficient(exact)))
        let terms = rise.terms(linear: linear, power: exact, knee: bend, rollOff: rollOff.map(standard) ?? 0)
        let attainable = try Limits(
            low: lows, ratio: reachable, knee: rollOff.map { end throws(PointerError) in try kneeRange(before: end) } ?? knees, rollOff: rollOffs, linear: usable, power: powers,
            kneeSeparation: limits.kneeSeparation, rollOffSeparation: limits.rollOffSeparation)
        let requested = Request(low: request.low, ratio: wanted, knee: request.knee, rise: rise, rollOff: request.rollOff)
        return try Projection(requested: requested, accepted: accepted, limits: attainable, parameters: ParametricCurve(terms), base: base, gain: gain)
    }

    // --- [PHYSICAL_REFERENCES]

    public func projecting(_ edit: Edit, from curve: ParametricCurve, reference: Double) throws(PointerError) -> (parameters: ParametricCurve, reading: Reading) {
        try Range.positive.check(reference)
        try PointerError.require(reference > slow, .singular)
        let parameters =
            switch edit {
            case .low(let low): try adjusting(curve, to: low, reference: nil)
            case .ratio(let ratio): try adjusting(curve, to: ratio, reference: reference)
            case .knee(let speed, nil): try moving(.knee, of: curve, to: speed)
            case .rollOff(let speed): try moving(.rollOff, of: curve, to: speed)
            case .knee, .rise: throw PointerError.unsupportedDomain
            }
        return (parameters, try reading(of: parameters, reference: reference))
    }

    private func moving(_ term: ParametricCurve.Term, of curve: ParametricCurve, to speed: Double?) throws(PointerError) -> ParametricCurve {
        let input = try speed.map { speed throws(PointerError) in
            let range = try term == .knee ? kneeRange(before: curve.transition(.rollOff).map(self.speed(for:))) : rollOffRange(after: curve.transition(.knee).map(self.speed(for:)) ?? slow)
            return try standard(PointerError.require(range, or: .infeasible).clamping(speed.finite))
        }
        return try curve.replacing(term, with: input ?? 0)
    }

    private func adjusting(_ curve: ParametricCurve, to requested: Double, reference: Double?) throws(PointerError) -> ParametricCurve {
        try Range.finite.check(requested)
        let (term, bounds, allowed): (ParametricCurve.Term, ClosedRange<Double>, ClosedRange<Double>?) =
            reference == nil ? (.linear, limits.linear, limits.low) : (.parabolic, limits.power, limits.ratio)
        let inputs = try reference.map(reports(at:))
        let target = allowed?.clamping(requested) ?? requested
        let fixed = try curve.encoded()
        let current = fixed[term]
        let start = standard(slow)
        let end = inputs?.next?.input ?? inputs?.input ?? start
        let usesRoot = fixed.transition(.rollOff).map { end > $0 } ?? false
        let sign = term == .parabolic && curve[term].sign == .minus ? -1 : 1
        let unit = Double.fixedPointScale
        let words = Int(bounds.lowerBound * unit)...Int(bounds.upperBound * unit)
        func measurement(_ word: Int) -> (word: Int, low: Double, value: Double) {
            switch fixed.tuning(term, to: Int32(sign * word)) {
            case nil: return (word, 0, 0)
            case let parameters?:
                let model = AccelerationCurve.parametric(parameters)
                let low = model.gain(at: start, scale: 1)
                let value = inputs.map { $0.gains(using: model, scale: 1).average / low } ?? (scale * low)
                return (word, low, value)
            }
        }
        func usable(_ word: Int) -> Bool {
            let point = measurement(word)
            return point.low > 0 && !point.value.isNaN
        }
        let first = usable(words.lowerBound) ? words.lowerBound : (words.lowerBound..<(words.upperBound + 1)).partitioningIndex(where: usable)
        try PointerError.require(first <= words.upperBound, .infeasible)
        let original = max(first, Int(bounds.clamping(Double(sign) * current) * unit))
        func extremum(_ precedes: @escaping (Double, Double) -> Bool) -> [Int] {
            func refine(_ span: ClosedRange<Int>) -> ClosedRange<Int>? {
                let third = (span.upperBound - span.lowerBound) / 3
                let left = span.lowerBound + third
                let right = span.upperBound - third
                let towardRight = precedes(measurement(right).value, measurement(left).value)
                let bounds = towardRight ? (left, span.upperBound) : (span.lowerBound, right)
                return bounds.0...bounds.1
            }
            let spans = sequence(first: first...words.upperBound, next: refine)
            return spans.first { span in span.count <= 3 }.map { Array($0) } ?? []
        }
        let extrema = usesRoot ? extremum(<) + extremum(>) : []
        let anchors = Set([first, original, words.upperBound] + extrema).sorted().map(measurement)
        let brackets = anchors.adjacentPairs().filter { left, right in min(left.value, right.value) < target && target < max(left.value, right.value) }
        let choices = brackets.lazy.flatMap { left, right -> [Int] in
            let a = (left.value - target) * (term == .linear ? 1 : left.low)
            let b = (right.value - target) * (term == .linear ? 1 : right.low)
            let fraction = a / (a - b)
            let (lo, hi) = (Double(left.word), Double(right.word))
            let position = term == .linear ? lo.addingProduct(fraction, hi - lo) : (lo * lo).addingProduct(fraction, (hi - lo) * (hi + lo)).squareRoot()
            let exact = usesRoot || !(a - b).isFinite ? nil : Int(exactly: position.rounded(.up))
            let next =
                exact
                ?? (left.word..<right.word).partitioningIndex { word in
                    let value = measurement(word).value
                    return left.value <= right.value ? value >= target : value <= target
                }
            return [max(left.word, next - 1), min(right.word, next)]
        }
        let candidates = chain(anchors, choices.map(measurement)).lazy.compactMap { point -> AccelerationCurve.Selection? in
            point.low > 0 ? .init(index: Double(sign * point.word) / unit, reading: point.value) : nil
        }
        let selected = try AccelerationCurve.selection(among: candidates, nearest: target, current: current, by: .difference)
        return try selected.index == current ? curve : curve.replacing(term, with: selected.index)
    }

    // --- [FITTING]

    public func fitting(
        low: Double, samples: [(speed: Double, value: Double, weight: Double)], knees: [Double], rises: [Rise] = Rise.allCases
    ) throws(PointerError) -> (projection: Projection, squaredError: Double, maximumError: Double) {
        try Range.positive.check(low)
        let observations = try samples.map { speed, value, weight throws(PointerError) in
            try Range.positive.check(speed, weight)
            try Range.finite.check(value)
            return (reports: try reports(at: speed), value: value, weight: weight)
        }
        let start = standard(slow)
        let informative = observations.lazy.filter { row in row.reports.input != start || (row.reports.next?.input ?? start) != start }
        let largest = try PointerError.require(informative.map(\.weight).max(), or: .singular)
        let range = try kneeRange()
        let candidates = try knees.map { knee throws(PointerError) in
            try Range.positive.check(knee)
            return (requested: knee, accepted: range.clamping(knee))
        }.uniqued(on: \.accepted)
        func fit(_ candidate: (requested: Double, accepted: Double), _ rise: Rise) throws(PointerError) -> (projection: Projection, squaredError: Double, maximumError: Double)? {
            let knee = candidate.accepted
            let bend = standard(knee)
            let delta = rise.difference(from: start, to: bend)
            let basis = try AccelerationCurve.parametric(ParametricCurve(rise.terms(linear: -rise.basis(at: start), power: 1, knee: bend)))
            let request = Request(low: low, ratio: 1, knee: candidate.requested, rise: rise, rollOff: nil)
            func ratio(_ accepted: Double) throws(PointerError) -> Double {
                let (cross, square) = informative.reduce((0.0, 0.0)) { sums, row in
                    let value = row.reports.gains(using: basis, scale: 1 / delta).average
                    let weighted = row.weight.scaled(by: value, dividedBy: largest)
                    return (sums.0.addingProduct(weighted, row.value - accepted), sums.1.addingProduct(weighted, value))
                }
                try PointerError.require(square > 0 && square.isFinite && cross.isFinite, .singular)
                return min(Double.greatestFiniteMagnitude, 1 + max(0, cross / square) / accepted)
            }
            do throws(PointerError) {
                let fit = try projection(for: request, knee: knee, knees: range, ratio: ratio)
                let fitted = AccelerationCurve.parametric(fit.parameters)
                let (squared, maximum) = observations.reduce((0.0, 0.0)) { errors, row in
                    let magnitude = abs(row.reports.gains(using: fitted, scale: scale).average - row.value)
                    return (errors.0.addingProduct(row.weight * magnitude, magnitude), max(errors.1, magnitude))
                }
                return squared.isFinite ? (fit, squared, maximum) : nil
            } catch .singular, .infeasible { return nil }
        }
        let fits = try product(candidates, Array(rises.uniqued())).map { candidate, rise throws(PointerError) in try fit(candidate, rise) }
        return try PointerError.require(fits.lazy.compactMap(\.self).min { left, right in left.squaredError < right.squaredError }, or: .singular)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ClosedRange<Double> {
    fileprivate static func grid(from lower: Double, through upper: Double) -> Self? {
        let first = Swift.max(lower, Double.fixedPointRange.lowerBound).fixedPoint(.up)
        let last = Swift.min(upper, Double.fixedPointRange.upperBound).fixedPoint(.down)
        return first <= last ? first...last : nil
    }

    fileprivate func overlap(_ other: Self?) -> Self? {
        let other = other ?? self
        return overlaps(other) ? clamped(to: other) : nil
    }

    fileprivate func intersection(_ other: Self?) throws(PointerError) -> Self { try PointerError.require(overlap(other), or: .infeasible) }

    fileprivate func requiring(_ factor: Double, atLeast minimum: Double) throws(PointerError) -> Self {
        switch factor {
        case 0: return try PointerError.require(minimum <= 0 ? self : nil, or: .infeasible)
        case 0...: return try intersection((minimum / factor)...Double.infinity)
        default: return try intersection(-Double.infinity...(minimum / factor))
        }
    }
}
