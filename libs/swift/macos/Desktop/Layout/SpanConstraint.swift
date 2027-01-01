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
        self.weight = weight.isFinite ? (weight > 0 ? weight : .leastNormalMagnitude) : 1
    }

    fileprivate func clamped(_ length: Double) -> Double { Swift.min(Swift.max(length, min), max) }

    fileprivate struct Level: Comparable, Sendable {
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
        case .fraction(let ratio) where ratio.isFinite:
            let length = available * min(max(ratio, ratios.lowerBound), ratios.upperBound)
            return length.isFinite ? length : nil
        case .points(let value) where value.isFinite: return value
        case .fraction, .points, .fillRemaining: return nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [SpanConstraint] {
    public func spans(in availableSpace: Double, gap: Double) -> [Double] {
        let spacing = gap.isFinite ? Swift.max(0, gap) * Double(Swift.max(0, count - 1)) : 0
        let usable = Swift.min(Swift.max(0, availableSpace - spacing), .greatestFiniteMagnitude)
        switch count {
        case 0: return []
        case 1: return [self[0].clamped(Swift.min(usable, self[0].preferred ?? usable))]
        case _ where allSatisfy({ $0.preferred == nil }): return filled(to: usable)
        default:
            let preferred = map { constraint in constraint.preferred.map(constraint.clamped) ?? constraint.min }
            return switch preferred.reduce(usable, -) {
            case ..<0: zip(self, preferred).map { constraint, length in SpanConstraint(min: constraint.min, max: length, weight: length) }.filled(to: usable)
            case _ where allSatisfy({ $0.preferred != nil }): preferred
            default: zip(self, preferred).map { constraint, length in constraint.preferred == nil ? constraint : SpanConstraint(min: length, max: length) }.filled(to: usable)
            }
        }
    }

    private func filled(to usable: Double) -> [Double] {
        let shares = map(\.weight).distributing(usable)
        return zip(self, shares).allSatisfy { span, share in span.min <= share && share <= span.max } ? shares : bounded(to: usable)
    }

    private func bounded(to usable: Double) -> [Double] {
        let bounds = map { span in (lower: SpanConstraint.Level(span.min, over: span.weight), upper: span.max.isFinite ? SpanConstraint.Level(span.max, over: span.weight) : nil) }
        let levels = chain(bounds.lazy.map(\.lower), bounds.lazy.compactMap(\.upper)).sorted()
        let pivot = levels.partitioningIndex { level in lazy.reductions(0.0) { total, span in total + span.clamped(level.scaled(by: span.weight)) }.contains { $0 >= usable } }
        let (lower, upper) = (levels.element(at: pivot - 1), levels.element(at: pivot))
        let fixed = zip(self, bounds).map { span, bound -> Double? in
            switch (lower, upper, bound.upper) {
            case (_, let high?, _) where bound.lower >= high: span.min
            case (let low?, _, let maximum?) where maximum <= low: span.max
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
        let sum = reduce(0, +)
        switch total / sum {
        case _ where sum <= 0 || total <= 0: return Self(repeating: 0, count: count)
        case let unit where unit.isNormal: return map { Swift.min(total, $0 * unit) }
        default:
            let largest = self.max() ?? 0
            let share = total / reduce(0) { sum, weight in sum + weight / largest }
            return map { weight in SpanConstraint.Level(weight, over: largest).scaled(by: share) }
        }
    }
}

extension RandomAccessCollection where Index == Int { func element(at index: Int) -> Element? { indices.contains(index) ? self[index] : nil } }
