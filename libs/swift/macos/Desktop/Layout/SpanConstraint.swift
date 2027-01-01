internal import Algorithms
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct SpanConstraint: Hashable, Sendable {
    public let preferred: Double?
    public let min: Double
    public let max: Double
    public let weight: Double

    public init(preferred: Double? = nil, min: Double = 100, max: Double = .infinity, weight: Double = 1) {
        self.preferred = preferred.flatMap { value in value.isFinite ? value : nil }
        self.min = min.isFinite ? Swift.max(0, min) : 0
        self.max = max.isNaN ? .infinity : Swift.max(self.min, max)
        self.weight = weight.isFinite ? Swift.max(.leastNormalMagnitude, weight) : 1
    }

    fileprivate func clamped(_ length: Double) -> Double { Swift.min(Swift.max(length, min), max) }

    fileprivate struct Level: Comparable {
        let exponent: Int
        let significand: Double

        init(_ bound: Double, over weight: Double) {
            let ratio = bound.significand / weight.significand
            exponent = bound == 0 ? .min : bound.exponent - weight.exponent + ratio.exponent
            significand = ratio.significand
        }

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.exponent, lhs.significand) < (rhs.exponent, rhs.significand) }

        func scaled(by weight: Double) -> Double { significand == 0 || weight == 0 ? 0 : Double(sign: .plus, exponent: exponent + weight.exponent, significand: significand * weight.significand) }
    }
}

@TaggedCodable public enum ProportionalSize: Hashable, Sendable {
    case fraction(ratio: Double)
    case points(value: Double)
    case fillRemaining

    func resolved(in available: Double, ratios: ClosedRange<Double>) -> Double? {
        switch self {
        case .fraction(let ratio): available * min(max(ratio, ratios.lowerBound), ratios.upperBound)
        case .points(let value): value
        case .fillRemaining: nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [SpanConstraint] {
    public func spans(in availableSpace: Double, gap: Double) -> [Double] {
        let usable = Swift.min(Swift.max(0, availableSpace - Swift.max(0, gap) * Double(Swift.max(0, count - 1))), .greatestFiniteMagnitude)
        switch first(where: { $0.preferred != nil }) {
        case nil: return allSatisfy { $0.min == 0 && $0.max == .infinity } ? map(\.weight).distributing(usable) : filled(to: usable)
        case .some:
            let preferred = map { constraint in constraint.preferred.map(constraint.clamped) }
            let slack = zip(self, preferred).reduce(usable) { remaining, pair in remaining - (pair.1 ?? pair.0.min) }
            return zip(self, preferred).map { (constraint: SpanConstraint, length: Double?) -> SpanConstraint in
                switch (slack, length) {
                case (..<0, _): SpanConstraint(min: constraint.min, max: length ?? constraint.min, weight: length ?? constraint.min)
                case (_, let length?): SpanConstraint(min: length, max: length)
                case (_, nil): constraint
                }
            }.filled(to: usable)
        }
    }

    private func filled(to usable: Double) -> [Double] {
        let minima = lazy.map { span in SpanConstraint.Level(span.min, over: span.weight) }
        let maxima = lazy.filter(\.max.isFinite).map { span in SpanConstraint.Level(span.max, over: span.weight) }
        let levels = chain(minima, maxima).sorted()
        let pivot = levels.partitioningIndex { level in
            let totals = lazy.reductions(0.0) { total, span in total + span.clamped(level.scaled(by: span.weight)) }
            return totals.contains { $0 >= usable }
        }
        let (lower, upper) = (levels.element(at: pivot - 1), levels.element(at: pivot))
        let fixed = map { span -> Double? in
            switch (lower, upper) {
            case (_, let high?) where SpanConstraint.Level(span.min, over: span.weight) >= high: span.min
            case (let low?, _) where span.max.isFinite && SpanConstraint.Level(span.max, over: span.weight) <= low: span.max
            default: nil
            }
        }
        let remaining = fixed.reduce(usable) { total, length in total - (length ?? 0) }
        let shares = zip(self, fixed).map { span, length in length == nil ? span.weight : 0 }.distributing(Swift.max(0, remaining))
        return indices.map { index in fixed[index] ?? self[index].clamped(shares[index]) }
    }
}

extension [Double] {
    func distributing(_ total: Double) -> [Double] {
        switch self.max() {
        case let largest? where largest > 0 && total > 0:
            let share = total / reduce(0) { sum, weight in sum + weight / largest }
            return map { weight in SpanConstraint.Level(weight, over: largest).scaled(by: share) }
        default: return Self(repeating: 0, count: count)
        }
    }
}

extension RandomAccessCollection where Index == Int { func element(at index: Int) -> Element? { indices.contains(index) ? self[index] : nil } }
