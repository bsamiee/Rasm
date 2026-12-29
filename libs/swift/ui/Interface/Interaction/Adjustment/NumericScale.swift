internal import Algorithms
internal import CoreFoundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumericScale: Hashable, Sendable {
    public private(set) var range: ClosedRange<Double>
    public private(set) var neutral: Double?
    public let neutralReach: Double
    public let step: Double?
    public let snaps: Bool
    public let increment: Double
    private let origin: Double
    private let end: Double

    public init(in range: ClosedRange<Double> = -.infinity ... .infinity, step: Double? = nil, neutral: Double? = nil, neutralReach: Double = 0, snaps: Bool = true, subdivisions: Int = 100) {
        let limit = Double.greatestFiniteMagnitude
        let (lower, upper) = (min(max(range.lowerBound, -limit), limit), min(max(range.upperBound, -limit), limit))
        let divisions = Double(max(1, subdivisions))
        self.range = lower...upper
        self.step = step.flatMap(\.positiveFinite)
        self.neutral = neutral.flatMap { lower...upper ~= $0 ? $0 : nil }
        self.neutralReach = neutralReach
        self.snaps = snaps
        increment = self.step ?? (lower > -limit && upper < limit ? (upper / divisions - lower / divisions).positiveFinite : nil) ?? 1
        origin = lower > -limit ? lower : min(0, upper)
        end = upper
    }

    public var isBounded: Bool { range.lowerBound > -.greatestFiniteMagnitude && range.upperBound < .greatestFiniteMagnitude }

    public func restricted(to limits: ClosedRange<Double>?) -> Self {
        var scale = self
        scale.range = limits.map { clamp($0.lowerBound)...clamp($0.upperBound) } ?? range
        scale.neutral = neutral.flatMap { scale.range ~= $0 ? $0 : nil }
        return scale
    }

    public func clamp(_ value: Double) -> Double { min(max(value.isNaN ? origin : value, range.lowerBound), range.upperBound) }

    func isEndOrNeutral(_ value: Double) -> Bool { value == range.lowerBound || value == range.upperBound || value == neutral }

    // --- [STOPS]

    public func nearestStop(to value: Double) -> Double {
        let value = clamp(value)
        switch step {
        case nil: return value
        case let step?:
            let nearby = stops(near: value, step: step, rounded: .toNearestOrAwayFromZero)
            let candidates = [nearby(-1), nearby(0), nearby(1), end, neutral ?? end]
            return candidates.lazy.filter(range.contains).min { left, right in (abs(left - value), -abs(left)) < (abs(right - value), -abs(right)) } ?? value
        }
    }

    public func snap(_ value: Double) -> Double {
        let value = clamp(value)
        return switch neutral {
        case let neutral? where abs(value - neutral) <= neutralReach: neutral
        default: snaps ? nearestStop(to: value) : value
        }
    }

    public func ticks(fitting count: Int) -> [Double] {
        switch step {
        case nil: return neutral.map { [$0] } ?? []
        case let step?:
            let (first, last) = (index(of: range.lowerBound, step: step, rounded: .up), index(of: range.upperBound, step: step, rounded: .down))
            let intervals = Int(exactly: last - first)
            let fitting = intervals.flatMap { (0..<max(0, count)).contains($0) ? $0 + 1 : nil } ?? 0
            let steps = (0..<fitting).map { stop(first + Double($0), step: step) }
            let others = [steps.isEmpty ? nil : end, neutral].compacted()
            return Set(steps).union(others).filter(range.contains).sorted()
        }
    }

    private func intervals(along length: CGFloat, every spacing: CGFloat) -> Int? { Int(exactly: ((length.nonnegativeFinite ?? 0) / (spacing.positiveFinite ?? 1)).rounded(.down)) }

    func ticks(along length: CGFloat, every spacing: CGFloat) -> [Double] { ticks(fitting: intervals(along: length, every: max(1, spacing)) ?? .max) }

    func marks(around value: Double, along length: CGFloat, every spacing: CGFloat) -> [(index: Double, value: Double)] {
        let radius = (intervals(along: length, every: spacing) ?? 0) / 2 + 1
        let nearest = ((clamp(value) - origin) / increment).rounded()
        return (-radius...radius).map { offset in
            let index = nearest + Double(offset)
            let value: Double = step.map { stop(index, step: $0) } ?? origin + index * increment
            return (index, value)
        }.filter { mark in range ~= mark.value }
    }

    // --- [MOVEMENT]

    public func advance(_ value: Double, by steps: Double) -> Double {
        let value = clamp(value)
        let direction: FloatingPointRoundingRule = steps > 0 ? .down : .up
        let next: Double =
            switch step {
            case let step? where snaps && steps == steps.rounded(): nearestStop(to: stops(near: value, step: step, rounded: direction)(steps))
            default: clamp(shortened(value + steps * increment, to: steps * increment, beside: value))
            }
        return switch steps {
        case ..<0: min(value, next)
        case let amount where amount > 0: max(value, next)
        default: value
        }
    }

    func resting(at cursor: Double, from value: Double? = nil, factor: Double = 1) -> Double {
        let cursor = clamp(cursor)
        let isFine = factor < 1
        let snapped = isFine ? cursor : snap(cursor)
        let isExact = !isFine && snaps && step != nil || snapped != cursor || isEndOrNeutral(cursor)
        let next = isExact ? snapped : clamp(rounded(cursor, to: increment * min(1, factor) / 10))
        return value.map { value in cursor < value ? min(value, next) : max(value, next) } ?? next
    }

    // --- [POSITION]

    public func fraction(of value: Double) -> Double {
        let (lower, upper) = (range.lowerBound, range.upperBound)
        return switch upper - lower {
        case 0: 0
        case .infinity: (clamp(value) / 2 - lower / 2) / (upper / 2 - lower / 2)
        case let width: (clamp(value) - lower) / width
        }
    }

    public func value(at fraction: Double) -> Double {
        let fraction = min(max(fraction, 0), 1)
        return clamp(range.lowerBound * (1 - fraction) + range.upperBound * fraction)
    }

    // --- [ROUNDING]

    var fractionDigits: Int { Int(min(max(places(of: increment) + 1, 0), places(of: .leastNonzeroMagnitude))) }

    private func places(of unit: Double) -> Double { (-log10(abs(unit))).rounded(.up) }

    private func index(of value: Double, step: Double, rounded rule: FloatingPointRoundingRule) -> Double {
        let distance = value - origin
        let index = distance.isFinite ? distance / step : value / step - origin / step
        return abs(index - index.rounded()) <= 4 * (index.ulp + max(value.ulp, origin.ulp) / step) ? index.rounded() : index.rounded(rule)
    }

    private func stops(near value: Double, step: Double, rounded rule: FloatingPointRoundingRule) -> (Double) -> Double {
        let position = index(of: value, step: step, rounded: rule)
        switch position {
        case let index where index.isFinite: return { stop(index + $0, step: step) }
        default:
            let offset = (value.remainder(dividingBy: step) - origin.remainder(dividingBy: step)).remainder(dividingBy: step)
            let index = (offset / step).rounded(rule)
            return { (value - offset).addingProduct(index + $0, step) }
        }
    }

    private func stop(_ index: Double, step: Double) -> Double { min(shortened(origin.addingProduct(index, step), to: step, beside: origin), end) }

    private func shortened(_ value: Double, to unit: Double, beside other: Double) -> Double {
        let short = rounded(value, to: unit / 1000)
        return abs(short - value) <= 4 * max(value.ulp, other.ulp) ? short : value
    }

    private func rounded(_ value: Double, to unit: Double) -> Double {
        let places = places(of: unit)
        let power = pow(10, abs(places))
        let rounded = places < 0 ? (value / power).rounded() * power : (value * power).rounded() / power
        return rounded.isFinite ? rounded : value
    }
}
