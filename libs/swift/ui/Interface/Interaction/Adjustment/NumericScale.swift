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

    public init(in range: ClosedRange<Double> = -.infinity ... .infinity, step: Double? = nil, neutral: Double? = nil, neutralReach: Double = 0, snaps: Bool = true) {
        let limit = Double.greatestFiniteMagnitude
        let (lower, upper) = (min(max(range.lowerBound, -limit), limit), min(max(range.upperBound, -limit), limit))
        let hundredth = lower > -limit && upper < limit ? upper / 100 - lower / 100 : 0
        self.range = lower...upper
        self.step = step.flatMap { $0 > 0 && $0.isFinite ? $0 : nil }
        self.neutral = neutral.flatMap { lower...upper ~= $0 ? $0 : nil }
        self.neutralReach = neutralReach
        self.snaps = snaps
        increment = self.step ?? (hundredth > 0 ? hundredth : 1)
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

    // --- [STOPS]

    public func nearestStop(to value: Double) -> Double {
        let value = clamp(value)
        switch step {
        case nil: return value
        case let step?:
            let nearest = ((value - origin) / step).rounded()
            let stops: [Double] = [stop(nearest - 1, step: step), stop(nearest, step: step), stop(nearest + 1, step: step), end, neutral ?? end]
            return stops.filter(range.contains).min { left, right in (abs(left - value), -abs(left)) < (abs(right - value), -abs(right)) } ?? value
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
        case nil: return Array([neutral].compacted())
        case let step?:
            let (first, last) = (index(of: range.lowerBound, step: step, rounded: .up), index(of: range.upperBound, step: step, rounded: .down))
            let fitting = last - first < Double(count) ? 0..<max(Int(last - first) + 1, 0) : 0..<0
            let steps = fitting.map { stop(first + Double($0), step: step) }
            let others = [steps.isEmpty ? nil : end, neutral].compacted()
            return Set(steps).union(others).filter(range.contains).sorted()
        }
    }

    func ticks(along length: CGFloat, every spacing: CGFloat) -> [Double] { ticks(fitting: Int(min(max(length / max(spacing, 1), 0), 10_000))) }

    func marks(around value: Double, within steps: Int) -> [(index: Double, value: Double)] {
        let nearest = ((clamp(value) - origin) / increment).rounded()
        return (0...2 * max(steps, 0)).map { offset in
            let index = nearest + Double(offset - steps)
            let value: Double = step.map { stop(index, step: $0) } ?? origin + index * increment
            return (index, value)
        }.filter { mark in range ~= mark.value }
    }

    // --- [MOVEMENT]

    public func advance(_ value: Double, by steps: Double) -> Double {
        let value = clamp(value)
        let next: Double =
            switch step {
            case let step? where snaps && steps == steps.rounded(): nearestStop(to: stop(index(of: value, step: step, rounded: steps > 0 ? .down : .up) + steps, step: step))
            default: clamp(shortened(value + steps * increment, to: steps * increment, beside: value))
            }
        return steps > 0 ? max(value, next) : steps < 0 ? min(value, next) : value
    }

    func resting(at cursor: Double, from value: Double? = nil, isFine: Bool = false) -> Double {
        let cursor = clamp(cursor)
        let snapped = isFine ? cursor : snap(cursor)
        let isExact = !isFine && snaps && step != nil || snapped != cursor || [range.lowerBound, range.upperBound, neutral].contains(cursor)
        let next = isExact ? snapped : clamp(rounded(cursor, to: increment / (isFine ? 100 : 10)))
        return value.map { value in cursor < value ? min(value, next) : max(value, next) } ?? next
    }

    // --- [POSITION]

    public func fraction(of value: Double) -> Double {
        let (lower, upper) = (range.lowerBound / 2, range.upperBound / 2)
        return lower < upper ? (clamp(value) / 2 - lower) / (upper - lower) : 0
    }

    public func value(at fraction: Double) -> Double {
        let fraction = min(max(fraction, 0), 1)
        return clamp(range.lowerBound * (1 - fraction) + range.upperBound * fraction)
    }

    // --- [ROUNDING]

    var fractionDigits: Int { min(max(Int(places(of: increment / 10)), 0), 15) }

    private func places(of unit: Double) -> Double { (-log10(abs(unit))).rounded(.up) }

    private func index(of value: Double, step: Double, rounded rule: FloatingPointRoundingRule) -> Double {
        let index = (value - origin) / step
        return abs(index - index.rounded()) <= 4 * (index.ulp + max(value.ulp, origin.ulp) / step) ? index.rounded() : index.rounded(rule)
    }

    private func stop(_ index: Double, step: Double) -> Double { min(shortened(origin + index * step, to: step, beside: origin), end) }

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
