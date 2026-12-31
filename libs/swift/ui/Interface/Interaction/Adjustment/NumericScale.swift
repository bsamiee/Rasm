internal import Algorithms
internal import CoreFoundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumericScale: Hashable, Sendable {
    public enum Position: Hashable, Sendable {
        case linear
        case logarithmic
    }

    public enum Stops: Hashable, Sendable {
        case continuous
        case preferred(Double, snaps: Bool = true)
        case grid(Double)
        case values([Double])
        case subsets(of: UInt32, significantBits: Int = UInt32.bitWidth)
    }

    private struct Subsets: Hashable, Sendable {
        let start: Int
        let highest: UInt32
        let lower: UInt32

        var end: Int { start + (1 << lower.nonzeroBitCount) }

        func member(at index: Int) -> UInt32 { lower.setBits.enumerated().reduce(highest) { value, bit in value | (UInt32(truncatingIfNeeded: (index - start) >> bit.offset) & 1) << bit.element } }

        static func groups(of mask: UInt32, precision: Int) -> [Self] {
            mask.setBits.reductions(Self(start: 0, highest: 0, lower: 0)) { previous, bit in
                let highest = UInt32(1) << bit
                return Self(start: previous.end, highest: highest, lower: mask & (highest - 1) & UInt32.max << max(0, bit + 1 - precision))
            }
        }
    }

    private enum Choices: Hashable, Sendable {
        case values([Double])
        case subsets([Subsets])

        var indices: Range<Int> {
            switch self {
            case .values(let values): values.indices
            case .subsets(let groups): 0..<(groups.last?.end ?? 0)
            }
        }

        subscript(index: Int) -> Double {
            switch self {
            case .values(let values): values[index]
            case .subsets(let groups): Double(groups[groups.partitioningIndex { $0.end > index }].member(at: index))
            }
        }
    }

    public private(set) var range: ClosedRange<Double>
    public private(set) var isEmpty = false
    private(set) var hasMinimum: Bool
    private(set) var hasMaximum: Bool
    public let neutralReach: Double
    public let step: Double?
    public let snaps: Bool
    public let increment: Double
    private let position: Position
    private let domain: ClosedRange<Double>
    private let reference: Double?
    private let origin: Double
    private let divisions: Double
    private let isRequired: Bool
    private let choices: Choices?
    private var attractions: [Double] = []
    private var reach = 0.0

    public init(in range: ClosedRange<Double> = -.infinity ... .infinity, step: Double? = nil, neutral: Double? = nil, neutralReach: Double = 0, snaps: Bool = true, subdivisions: Int = 100) {
        self.init(range, .linear, (step?.positiveFinite, snaps, false, nil), neutral: neutral, neutralReach: neutralReach, subdivisions: subdivisions)
    }

    public init?(in range: ClosedRange<Double>, position: Position, stops: Stops = .continuous, neutral: Double? = nil, neutralReach: Double = 0, subdivisions: Int = 100) {
        let progression: (step: Double?, snaps: Bool, isRequired: Bool, choices: Choices?)? =
            switch stops {
            case .continuous: (nil, true, false, nil)
            case .preferred(let step, let snaps): step.positiveFinite.map { ($0, snaps, false, nil) }
            case .grid(let step): step.positiveFinite.map { ($0, true, true, nil) }
            case .values(let values): values.allSatisfy(\.isFinite) && values.adjacentPairs().allSatisfy { previous, next in previous < next } ? (nil, true, true, .values(values)) : nil
            case .subsets(let mask, let precision): 1...UInt32.bitWidth ~= precision ? (nil, true, true, .subsets(Subsets.groups(of: mask, precision: precision))) : nil
            }
        let scale = progression.map { Self(range, position, $0, neutral: neutral, neutralReach: neutralReach, subdivisions: subdivisions) }
        switch scale {
        case let scale? where !scale.isEmpty && (position == .linear || range.lowerBound > 0 && range.upperBound.isFinite): self = scale
        default: return nil
        }
    }

    private init(
        _ range: ClosedRange<Double>, _ position: Position, _ progression: (step: Double?, snaps: Bool, isRequired: Bool, choices: Choices?), neutral: Double?, neutralReach: Double, subdivisions: Int
    ) {
        let (domain, divisions) = (range.finite, Double(max(1, subdivisions)))
        (self.range, self.domain, self.position, self.divisions) = (domain, domain, position, divisions)
        (step, snaps, isRequired, choices) = progression
        (hasMinimum, hasMaximum) = (range.lowerBound.isFinite, range.upperBound.isFinite)
        increment = progression.step ?? (hasMinimum && hasMaximum ? (domain.upperBound / divisions - domain.lowerBound / divisions).positiveFinite : nil) ?? 1
        origin = hasMinimum ? domain.lowerBound : min(0, domain.upperBound)
        reference = neutral.flatMap { domain ~= $0 ? $0 : nil }
        self.neutralReach = neutralReach
        isEmpty = !admitsStop
    }

    // --- [LIMITS]

    public var neutral: Double? { reference.flatMap { range ~= $0 ? $0 : nil } }
    public var isBounded: Bool { hasMinimum && hasMaximum }
    package var canMove: Bool { !isEmpty && advance(range.lowerBound, by: -.infinity) != advance(range.upperBound, by: .infinity) }
    var requiresProjection: Bool { position == .logarithmic || isRequired || reach > 0 || neutral != nil && neutralReach > 0 }
    private var admitsStop: Bool { !isRequired || candidates(near: range.lowerBound).contains(where: range.contains) }

    public func restricted(to limits: ClosedRange<Double>?) -> Self {
        limits.map { limits in
            var scale = self
            scale.range = clamp(limits.lowerBound)...clamp(limits.upperBound)
            (scale.hasMinimum, scale.hasMaximum) = (hasMinimum || limits.lowerBound.isFinite, hasMaximum || limits.upperBound.isFinite)
            scale.isEmpty = isEmpty || !range.overlaps(limits) || !scale.admitsStop
            return scale
        } ?? self
    }

    func field(in limits: ClosedRange<Double>?) -> Self {
        let extent = choices == nil ? limits : nil
        var scale = self
        scale.range = extent?.finite ?? range
        (scale.hasMinimum, scale.hasMaximum) = (extent?.lowerBound.isFinite ?? hasMinimum, extent?.upperBound.isFinite ?? hasMaximum)
        return scale.restricted(to: limits)
    }

    public func clamp(_ value: Double) -> Double { min(max(value.isNaN ? origin : value, range.lowerBound), range.upperBound) }

    // --- [POSITION]

    private func distance(from lower: Double, to upper: Double) -> Double {
        let distance = upper - lower
        return position == .linear || lower <= 0 ? distance : distance <= lower ? log1p(distance / lower) : log(upper) - log(lower)
    }

    private func fraction(of value: Double, in extent: ClosedRange<Double>) -> Double {
        let (lower, upper) = (extent.lowerBound, extent.upperBound)
        let width = distance(from: lower, to: upper)
        return switch value {
        case ...lower: 0
        case upper...: 1
        case _ where !width.isFinite: (value / 2 - lower / 2) / (upper / 2 - lower / 2)
        case _ where position == .linear || value - lower <= upper - value: distance(from: lower, to: value) / width
        default: 1 - distance(from: value, to: upper) / width
        }
    }

    private func value(at fraction: Double, in extent: ClosedRange<Double>) -> Double {
        let (lower, upper) = (extent.lowerBound, extent.upperBound)
        let width = distance(from: lower, to: upper)
        let value =
            switch fraction {
            case _ where !(fraction > 0): lower
            case 1...: upper
            case _ where position == .logarithmic && lower > 0: upper - lower <= lower ? lower.addingProduct(lower, expm1(fraction * width)) : exp(log(lower).addingProduct(fraction, width))
            default: lower * (1 - fraction) + upper * fraction
            }
        return min(max(value, lower), upper)
    }

    public func fraction(of value: Double) -> Double { fraction(of: clamp(value), in: range) }

    public func value(at fraction: Double) -> Double { value(at: fraction, in: range) }

    // --- [STOPS]

    public func attracting(_ values: [Double], within fraction: Double) -> Self {
        var scale = self
        scale.reach = fraction.positiveFinite ?? 0
        scale.attractions = scale.reach > 0 ? Set(values.filter(domain.contains)).sorted() : []
        return scale
    }

    private func closest(_ candidates: [Double], to value: Double) -> Double? {
        candidates.filter(range.contains).map { (distance(from: min($0, value), to: max($0, value)), -abs($0), $0) }.min { first, second in first < second }?.2
    }

    private func candidates(near value: Double) -> [Double] {
        let grid = gridStops(near: value, rounded: .down)
        let above = choices.map { choices in choices.indices.partitioningIndex { choices[$0] >= value } } ?? 0
        return choices.map { choices in [above - 1, above].filter(choices.indices.contains).map { choices[$0] } } ?? step.map { _ in
            [grid(0), grid(1), domain.upperBound] + [isRequired ? nil : neutral].compacted()
        } ?? []
    }

    public func nearestStop(to value: Double) -> Double {
        let value = clamp(value)
        return closest(isEmpty ? [] : candidates(near: value), to: value) ?? value
    }

    public func snap(_ value: Double) -> Double { snap(value, bypassingAttraction: false) }

    package func snap(_ value: Double, bypassingAttraction isBypassed: Bool) -> Double {
        let value = clamp(value)
        let place = fraction(of: value, in: domain)
        let near = attractions.filter { abs(fraction(of: $0, in: domain) - place) <= reach } + [neutral].compacted().filter { abs(value - $0) <= neutralReach }
        let candidate = isBypassed ? value : closest(near, to: value) ?? value
        return isRequired || snaps && !isBypassed && candidate == value ? nearestStop(to: candidate) : candidate
    }

    func isEndOrNeutral(_ value: Double) -> Bool { !isEmpty && [advance(value, by: -.infinity), advance(value, by: .infinity), neutral].contains(value) }

    func isStop(_ value: Double) -> Bool { !isEmpty && range.contains(value) && (candidates(near: value) + (isRequired ? [] : attractions)).contains(value) }

    // --- [INDICES]

    private func index(of value: Double) -> Double {
        let distance = value - origin
        let index = distance.isFinite ? distance / increment : value / increment - origin / increment
        return abs(index - index.rounded()) <= 4 * (index.ulp + max(value.ulp, origin.ulp) / increment) ? index.rounded() : index
    }

    private func gridStops(near value: Double, rounded rule: FloatingPointRoundingRule) -> (Double) -> Double {
        let start = index(of: value).rounded(rule)
        let offset = (value.remainder(dividingBy: increment) - origin.remainder(dividingBy: increment)).remainder(dividingBy: increment)
        return start.isFinite ? { gridStop(at: start + $0) } : { (value - offset).addingProduct((offset / increment).rounded(rule) + $0, increment) }
    }

    private func gridStop(at index: Double) -> Double { shortened(origin.addingProduct(index, increment), to: increment, beside: origin) }

    private var lastInterval: (start: Double, extent: ClosedRange<Double>)? {
        let last = index(of: domain.upperBound)
        let start = last.rounded(.down)
        return step != nil && last.isFinite && start < last ? (start, gridStop(at: start)...domain.upperBound) : nil
    }

    func coordinate(of value: Double) -> Double {
        let value = clamp(value)
        let index = index(of: value)
        switch (choices, lastInterval) {
        case (let choices?, _):
            let above = min(choices.indices.partitioningIndex { choices[$0] >= value }, choices.indices.upperBound - 1)
            let below = max(above - 1, 0)
            return Double(below) + fraction(of: value, in: choices[below]...choices[above])
        case (nil, let last?) where index > last.start: return last.start + (value > last.extent.upperBound ? 1 + (value - last.extent.upperBound) / increment : fraction(of: value, in: last.extent))
        case (nil, _): return step == nil && position == .logarithmic ? fraction(of: value, in: domain) * divisions : index
        }
    }

    private func value(atIndex index: Double) -> Double {
        switch (choices, lastInterval) {
        case (let choices?, _):
            let below = Int(min(max(index, 0), Double(choices.indices.upperBound - 1)))
            return value(at: index - Double(below), in: choices[below]...choices[min(below + 1, choices.indices.upperBound - 1)])
        case (nil, let last?) where index > last.start: return index > last.start + 1 ? last.extent.upperBound + (index - last.start - 1) * increment : value(at: index - last.start, in: last.extent)
        case (nil, _): return step == nil && position == .logarithmic ? value(at: index / divisions, in: domain) : gridStop(at: index)
        }
    }

    // --- [MOVEMENT]

    private func stop(_ steps: Double, from value: Double) -> Double {
        let isForward = steps > 0
        let next = gridStops(near: value, rounded: isForward ? .down : .up)(steps)
        let between = [domain.upperBound, isRequired ? nil : neutral].compacted().filter { isForward ? value < $0 && $0 < next : next < $0 && $0 < value }
        return choices.map { choices in
            let index = choices.indices.partitioningIndex { isForward ? choices[$0] > value : choices[$0] >= value }
            return choices[Int(min(max(Double(index) + steps - (isForward ? 1 : 0), 0), Double(choices.indices.upperBound - 1)))]
        } ?? (abs(steps) == 1 ? isForward ? between.min() : between.max() : nil) ?? next
    }

    func travelling(from value: Double, by steps: Double) -> Double {
        let value = clamp(value)
        let place = coordinate(of: value)
        let target = place.isFinite && (step != nil || choices != nil || position == .logarithmic) ? self.value(atIndex: place + steps) : value.addingProduct(steps, increment)
        return isEmpty || steps.isNaN ? value : clamp(steps.isFinite ? shortened(target, to: steps * increment, beside: value) : steps)
    }

    public func advance(_ value: Double, by steps: Double) -> Double {
        let value = clamp(value)
        let isWhole = steps == steps.rounded() && snaps && (step != nil || choices != nil)
        let next = isWhole && steps.isFinite && steps != 0 ? stop(steps, from: value) : travelling(from: value, by: steps)
        let legal = isWhole || isRequired ? nearestStop(to: next) : next
        return isEmpty || steps.isNaN || steps == 0 ? value : steps > 0 ? max(value, legal) : min(value, legal)
    }

    package func neighbor(of value: Double, by steps: Double) -> Double? {
        let next = advance(value, by: steps)
        return !isEmpty && (steps > 0 ? !(next <= value) : steps < 0 && !(next >= value)) ? next : nil
    }

    func isPassed(by value: Double, toward steps: Double) -> Bool { steps > 0 ? value > range.upperBound : value < range.lowerBound }

    func resting(at cursor: Double, from value: Double? = nil, factor: Double = 1, bypassingAttraction isBypassed: Bool? = nil) -> Double {
        let (cursor, isBypassed) = (clamp(cursor), isBypassed ?? (factor < 1))
        let snapped = snap(cursor, bypassingAttraction: isBypassed)
        let isExact = isRequired || !isBypassed && snaps && step != nil || snapped != cursor || isEndOrNeutral(cursor)
        let next = isExact ? snapped : clamp(rounded(cursor, to: increment * min(1, factor) / 10))
        return value.map { value in cursor < value ? min(value, next) : max(value, next) } ?? next
    }

    // --- [MARKS]

    private var indexBounds: ClosedRange<Double>? {
        let (first, last) = (coordinate(of: range.lowerBound).rounded(.up), coordinate(of: range.upperBound).rounded(.down))
        return isEmpty || first > last ? nil : first...last
    }

    public func ticks(fitting count: Int) -> [Double] {
        let bounds = step == nil && choices == nil ? nil : indexBounds
        let span = bounds.flatMap { Int(exactly: $0.upperBound - $0.lowerBound) } ?? .max
        let first = bounds?.lowerBound ?? 0
        func tick(_ offset: Int) -> Double { value(atIndex: first + Double(offset)) }
        let offsets: [Int] =
            switch count {
            case 1... where span < count: Array(0...span)
            case 1... where choices != nil && span < .max: (0..<count).map { slot in (0..<span).partitioningIndex { fraction(of: tick($0)) >= (count > 1 ? Double(slot) / Double(count - 1) : 1) } }
            default: []
            }
        return Set(offsets.map(tick) + [neutral].compacted()).filter { range.contains($0) && (!isRequired || isStop($0)) }.sorted()
    }

    private func room(along length: CGFloat, every spacing: CGFloat) -> Double { Double(((length.nonnegativeFinite ?? 0) / (spacing.positiveFinite ?? 1)).rounded(.down)) }

    func ticks(along length: CGFloat, every spacing: CGFloat, includingAttractions: Bool = false) -> [Double] {
        Set(ticks(fitting: Int(exactly: room(along: length, every: max(1, spacing))) ?? .max) + (includingAttractions && !isEmpty ? attractions.filter(range.contains) : [])).sorted()
    }

    func marks(around value: Double, along length: CGFloat, every spacing: CGFloat) -> [(index: Double, value: Double)] {
        let (center, room) = (coordinate(of: value).rounded(), room(along: length, every: spacing))
        let radius = (room / 2).rounded(.down) + 1
        let window = indexBounds.map { bounds in bounds.upperBound - bounds.lowerBound <= room ? bounds : bounds.clamped(to: (center - radius)...(center + radius)) }
        let span = window.flatMap { Int(exactly: $0.upperBound - $0.lowerBound) } ?? 0
        let marks = window.map { window in
            (0...span).map { offset in
                let index = window.lowerBound + Double(offset)
                return (index: index, value: self.value(atIndex: index))
            }
        }
        return (marks ?? []).filter { mark in range.contains(mark.value) }.uniqued(on: \.value)
    }

    // --- [ROUNDING]

    func fractionDigits(around value: Double) -> Int {
        let gaps = [-1, 1].compactMap { neighbor(of: value, by: $0) }.map { abs($0 - value) }
        return Int(min(max(places(of: min(increment, gaps.min() ?? increment)) + 1, 0), places(of: .leastNonzeroMagnitude)))
    }

    private func places(of unit: Double) -> Double { (-log10(abs(unit))).rounded(.up) }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension UInt32 { fileprivate var setBits: [Int] { (0..<bitWidth).filter { self >> $0 & 1 == 1 } } }

extension ClosedRange<Double> {
    fileprivate var finite: Self {
        let limit = Double.greatestFiniteMagnitude
        return Swift.min(Swift.max(lowerBound, -limit), limit)...Swift.min(Swift.max(upperBound, -limit), limit)
    }
}
