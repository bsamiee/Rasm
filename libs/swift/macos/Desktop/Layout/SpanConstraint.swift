internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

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
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension [SpanConstraint] {
    public func spans(in availableSpace: Double, gap: Double) -> [Double] {
        let usable = Swift.min(Swift.max(0, availableSpace - Swift.max(0, gap) * Double(Swift.max(0, count - 1))), .greatestFiniteMagnitude)
        let preferred = map { constraint in constraint.preferred.map(constraint.clamped) }
        let slack = zip(self, preferred).reduce(usable) { remaining, pair in remaining - (pair.1 ?? pair.0.min) }
        let spans = zip(self, preferred).map { (constraint: SpanConstraint, length: Double?) -> SpanConstraint in
            switch (slack, length) {
            case (..<0, _): SpanConstraint(min: constraint.min, max: length ?? constraint.min, weight: length ?? constraint.min)
            case (_, let length?): SpanConstraint(min: length, max: length)
            case (_, nil): constraint
            }
        }
        return spans.filled(to: usable, fixing: Array<Double?>(repeating: nil, count: count))
    }

    private func filled(to usable: Double, fixing fixed: [Double?]) -> [Double] {
        let remaining = Swift.max(0, usable - fixed.reduce(0) { total, length in total + (length ?? 0) })
        let shares = zip(self, fixed).map { span, length in length == nil ? span.weight : 0 }.distributing(remaining)
        let changes = indices.map { index in fixed[index] == nil ? self[index].clamped(shares[index]) - shares[index] : 0 }
        let excess = changes.reduce(0, +)
        let next = indices.map { index in fixed[index] ?? (excess == 0 || changes[index] != 0 && changes[index].sign == excess.sign ? self[index].clamped(shares[index]) : nil) }
        return next.contains(nil) ? filled(to: usable, fixing: next) : next.compactMap(\.self)
    }
}

extension [Double] {
    func distributing(_ total: Double) -> [Double] {
        let largest = self.max() ?? 1
        let share = total / reduce(0) { sum, weight in sum + weight / largest }
        return map { weight in
            let ratio = weight.significand / largest.significand
            return weight > 0 && share > 0
                ? Double(sign: .plus, exponent: weight.exponent - largest.exponent + ratio.exponent + share.exponent, significand: ratio.significand * share.significand) : 0
        }
    }
}

extension RandomAccessCollection where Index == Int { func element(at index: Int) -> Element? { indices.contains(index) ? self[index] : nil } }
