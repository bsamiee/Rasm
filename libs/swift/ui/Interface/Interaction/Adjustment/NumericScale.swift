internal import Algorithms
internal import CoreFoundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct NumericScale: Hashable, Sendable {
    public enum Position: Hashable, Sendable {
        case linear
        case logarithmic

        fileprivate func distance(from lower: Double, to upper: Double) -> Double {
            let distance = upper - lower
            return self == .linear || lower <= 0 ? distance : distance <= lower ? log1p(distance / lower) : log(upper) - log(lower)
        }

        fileprivate func fraction(of value: Double, in extent: ClosedRange<Double>) -> Double {
            let (lower, upper) = (extent.lowerBound, extent.upperBound)
            let width = distance(from: lower, to: upper)
            return switch value {
            case ...lower: 0
            case upper...: 1
            case _ where !width.isFinite: (value / 2 - lower / 2) / (upper / 2 - lower / 2)
            case _ where self == .linear || value - lower <= upper - value: distance(from: lower, to: value) / width
            default: 1 - distance(from: value, to: upper) / width
            }
        }

        fileprivate func value(at fraction: Double, in extent: ClosedRange<Double>) -> Double {
            let (lower, upper) = (extent.lowerBound, extent.upperBound)
            let width = distance(from: lower, to: upper)
            let value =
                switch fraction {
                case _ where !(fraction > 0): lower
                case 1...: upper
                case _ where self == .logarithmic && lower > 0: upper - lower <= lower ? lower.addingProduct(lower, expm1(fraction * width)) : exp(log(lower).addingProduct(fraction, width))
                default: lower * (1 - fraction) + upper * fraction
                }
            return min(max(value, lower), upper)
        }
    }

    public enum Reach: Hashable, Sendable {
        case fraction(Double)
        case distance(Double)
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

        func member(at index: Int) -> UInt32 {
            let local = UInt32(index - start)
            return lower.setBits.enumerated().reduce(highest) { value, bit in value | (local >> bit.offset & 1) << bit.element }
        }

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

        func neighbors(of value: Double) -> [Double] {
            let above = indices.partitioningIndex { self[$0] >= value }
            return [above - 1, above].filter(indices.contains).map { self[$0] }
        }
    }

    private enum Progression: Hashable, Sendable {
        case preferred(Double?, snaps: Bool)
        case grid(Double)
        case discrete(Choices)

        var rule: (step: Double?, snaps: Bool, required: Bool, choices: Choices?) {
            switch self {
            case .preferred(let step, let snaps): (step, snaps, false, nil)
            case .grid(let step): (step, true, true, nil)
            case .discrete(let choices): (nil, true, true, choices)
            }
        }
    }

    public private(set) var range: ClosedRange<Double>
    public var isEmpty: Bool { admittedBounds == nil }
    private var admittedBounds: ClosedRange<Double>?
    private(set) var hasMinimum: Bool
    private(set) var hasMaximum: Bool
    public let neutralReach: Double
    public var step: Double? { progression.rule.step }
    public var snaps: Bool { progression.rule.snaps }
    public let increment: Double
    private let position: Position
    private let domain: ClosedRange<Double>
    private let reference: Double?
    private let origin: Double
    private let divisions: Double
    private let progression: Progression
    private var isRequired: Bool { progression.rule.required }
    private var choices: Choices? { progression.rule.choices }
    private var attractions: [Double] = []
    private var reach = 0.0

    public init(in range: ClosedRange<Double> = -.infinity ... .infinity, step: Double? = nil, neutral: Double? = nil, neutralReach: Double = 0, snaps: Bool = true, subdivisions: Int = 100) {
        self.init(range, .linear, .preferred(step?.positiveFinite, snaps: snaps), neutral: neutral, neutralReach: neutralReach, subdivisions: subdivisions)
    }

    public init?(in range: ClosedRange<Double>, position: Position, stops: Stops = .continuous, neutral: Double? = nil, neutralReach: Double = 0, subdivisions: Int = 100) {
        let progression: Progression? =
            switch stops {
            case .continuous: .preferred(nil, snaps: true)
            case .preferred(let step, let snaps): step.positiveFinite.map { .preferred($0, snaps: snaps) }
            case .grid(let step): step.positiveFinite.map(Progression.grid)
            case .values(let values): values.allSatisfy(\.isFinite) && values.adjacentPairs().allSatisfy { previous, next in previous < next } ? .discrete(.values(values)) : nil
            case .subsets(let mask, let precision): 1...UInt32.bitWidth ~= precision ? .discrete(.subsets(Subsets.groups(of: mask, precision: precision))) : nil
            }
        let scale = progression.map { Self(range, position, $0, neutral: neutral, neutralReach: neutralReach, subdivisions: subdivisions) }
        switch scale {
        case let scale? where !scale.isEmpty && (position == .linear || range.lowerBound > 0 && range.upperBound.isFinite): self = scale
        case .some, nil: return nil
        }
    }

    public static func durations(_ range: ClosedRange<Duration>? = nil, in unit: Duration, step: Duration? = nil) -> Self {
        let bounds = range.map { $0.lowerBound[units: unit]...$0.upperBound[units: unit] } ?? 0...Double.infinity
        return unit > .zero ? Self(in: bounds, step: step.map { $0[units: unit] }) : .empty(at: 0)
    }

    public static func logarithmic(_ limits: ClosedRange<Double>) -> Self { Self(in: limits, position: .logarithmic) ?? .empty(at: limits.lowerBound) }

    public static func choices(_ values: some Sequence<Double>, position: Position = .logarithmic) -> Self? {
        let sorted = Set(values).sorted()
        return sorted.first.flatMap { first in sorted.allSatisfy(\.isFinite) ? Self(in: first...(sorted.last ?? first), position: position, stops: .values(sorted)) : nil }
    }

    private init(_ range: ClosedRange<Double>, _ position: Position, _ progression: Progression, neutral: Double?, neutralReach: Double, subdivisions: Int) {
        let (domain, divisions) = (range.finite, Double(max(1, subdivisions)))
        (self.range, self.domain, self.position, self.divisions) = (domain, domain, position, divisions)
        self.progression = progression
        (hasMinimum, hasMaximum) = (range.lowerBound.isFinite, range.upperBound.isFinite)
        increment = progression.rule.step ?? (hasMinimum && hasMaximum ? (domain.upperBound / divisions - domain.lowerBound / divisions).positiveFinite : nil) ?? 1
        origin = hasMinimum ? domain.lowerBound : min(0, domain.upperBound)
        reference = neutral.flatMap { domain ~= $0 ? $0 : nil }
        self.neutralReach = neutralReach
        admittedBounds = selectedBounds
    }

    // --- [LIMITS]

    package static func empty(at value: Double) -> Self {
        let point = value.isFinite ? value : 0
        var scale = Self(in: point...point)
        scale.admittedBounds = nil
        return scale
    }

    public var neutral: Double? { reference.flatMap { range.contains($0) && (!isRequired || isStop($0)) ? $0 : nil } }
    public var isBounded: Bool { hasMinimum && hasMaximum }
    public var canMove: Bool { movementBounds != nil }
    var movementBounds: ClosedRange<Double>? { admittedBounds.flatMap { $0.lowerBound < $0.upperBound ? $0 : nil } }
    var requiresProjection: Bool { position == .logarithmic || isRequired || reach > 0 || neutral != nil && neutralReach > 0 }

    private var selectedBounds: ClosedRange<Double>? {
        func endpoint(_ value: Double) -> Double? {
            let nearest = closest(candidates(near: value), to: value)
            return isRequired ? nearest : nearest ?? value
        }
        return switch progression {
        case .preferred(nil, _), .preferred(_, snaps: false): range
        case .grid, .preferred, .discrete: endpoint(range.lowerBound).flatMap { lower in endpoint(range.upperBound).map { upper in lower...upper } }
        }
    }

    public func restricted(to limits: ClosedRange<Double>?) -> Self {
        limits.map { limits in
            var scale = self
            scale.range = clamp(limits.lowerBound)...clamp(limits.upperBound)
            (scale.hasMinimum, scale.hasMaximum) = (hasMinimum || limits.lowerBound.isFinite, hasMaximum || limits.upperBound.isFinite)
            scale.admittedBounds = isEmpty || !range.overlaps(limits) ? nil : scale.selectedBounds
            return scale
        } ?? self
    }

    public func clamp(_ value: Double) -> Double { min(max(value.isNaN ? origin : value, range.lowerBound), range.upperBound) }

    func field(in limits: ClosedRange<Double>?) -> Self {
        let extent = choices == nil ? limits : nil
        var scale = self
        scale.range = extent?.finite ?? range
        (scale.hasMinimum, scale.hasMaximum) = (extent?.lowerBound.isFinite ?? hasMinimum, extent?.upperBound.isFinite ?? hasMaximum)
        return scale.restricted(to: limits)
    }

    // --- [POSITION]

    public func fraction(of value: Double) -> Double { position.fraction(of: clamp(value), in: range) }
    public func value(at fraction: Double) -> Double { position.value(at: fraction, in: range) }

    // --- [STOPS]

    public func attracting(_ values: [Double]? = nil, within reach: Reach) -> Self {
        var scale = self
        let fraction =
            switch reach {
            case .fraction(let value): value
            case .distance(let value): value / position.distance(from: domain.lowerBound, to: domain.upperBound)
            }
        scale.attractions = values.map { Set($0.filter(domain.contains)).sorted() } ?? attractions
        scale.reach = scale.attractions.isEmpty ? 0 : fraction.positiveFinite ?? 0
        return scale
    }

    public func nearestStop(to value: Double) -> Double {
        let value = clamp(value)
        return closest(isEmpty ? [] : candidates(near: value), to: value) ?? value
    }

    public func snap(_ value: Double, bypassingAttraction isBypassed: Bool = false) -> Double {
        let value = clamp(value)
        let attracted = isBypassed || isEmpty ? nil : attraction(to: value)
        return switch progression {
        case .grid, .discrete: nearestStop(to: attracted ?? value)
        case .preferred(.some, snaps: true) where !isBypassed: attracted ?? nearestStop(to: value)
        case .preferred: attracted ?? value
        }
    }

    private func attraction(to value: Double) -> Double? {
        let reference = neutral.flatMap { abs(value - $0) <= neutralReach ? $0 : nil }
        let nearby = reach == 0 ? [] : Choices.values(attractions).neighbors(of: value)
        let place = nearby.isEmpty ? 0 : position.fraction(of: value, in: domain)
        return closest(nearby.filter { abs(position.fraction(of: $0, in: domain) - place) <= reach } + [reference].compacted(), to: value)
    }

    func isEndOrNeutral(_ value: Double) -> Bool { !isEmpty && (value == neutral || value == admittedBounds?.lowerBound || value == admittedBounds?.upperBound) }
    func isStop(_ value: Double) -> Bool {
        !isEmpty && range.contains(value) && (candidates(near: value).contains(value) || !isRequired && Choices.values(attractions).neighbors(of: value).contains(value))
    }

    private func closest(_ candidates: [Double], to value: Double) -> Double? {
        candidates.filter(range.contains).map { (position.distance(from: min($0, value), to: max($0, value)), -abs($0), $0) }.min { first, second in first < second }?.2
    }

    private func candidates(near value: Double) -> [Double] {
        switch progression {
        case .preferred(nil, _): return []
        case .discrete(let choices): return choices.neighbors(of: value)
        case .grid, .preferred:
            let grid = gridStops(near: value, rounded: .down)
            return [grid(0), grid(1), domain.upperBound] + [isRequired ? nil : neutral].compacted()
        }
    }

    // --- [INDICES]

    private var lastInterval: (start: Double, extent: ClosedRange<Double>)? {
        step.flatMap { _ in
            let last = index(of: domain.upperBound)
            let start = last.rounded(.down)
            let lower = start < last ? gridStop(at: start) : domain.upperBound
            return lower < domain.upperBound ? (start, lower...domain.upperBound) : nil
        }
    }

    func coordinate(of value: Double) -> Double {
        let value = clamp(value)
        let index = index(of: value)
        switch (progression, lastInterval) {
        case (.discrete(let choices), _):
            let above = min(choices.indices.partitioningIndex { choices[$0] >= value }, choices.indices.upperBound - 1)
            let below = max(above - 1, 0)
            return Double(below) + position.fraction(of: value, in: choices[below]...choices[above])
        case (_, let last?) where value > last.extent.upperBound:
            let next = gridStop(at: last.start + 1)
            return value >= next ? index + 1 : last.start + 1 + position.fraction(of: value, in: last.extent.upperBound...next)
        case (_, let last?) where index > last.start: return last.start + position.fraction(of: value, in: last.extent)
        case (.preferred(nil, _), _) where position == .logarithmic: return position.fraction(of: value, in: domain) * divisions
        case (.preferred, _), (.grid, _): return index
        }
    }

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

    private func value(atIndex index: Double) -> Double {
        switch (progression, lastInterval) {
        case (.discrete(let choices), _):
            let below = Int(min(max(index, 0), Double(choices.indices.upperBound - 1)))
            return position.value(at: index - Double(below), in: choices[below]...choices[min(below + 1, choices.indices.upperBound - 1)])
        case (_, let last?) where index >= last.start + 2: return gridStop(at: index - 1)
        case (_, let last?) where index > last.start + 1: return position.value(at: index - last.start - 1, in: last.extent.upperBound...gridStop(at: last.start + 1))
        case (_, let last?) where index > last.start: return position.value(at: index - last.start, in: last.extent)
        case (.preferred(nil, _), _) where position == .logarithmic: return position.value(at: index / divisions, in: domain)
        case (.preferred, _), (.grid, _): return gridStop(at: index)
        }
    }

    // --- [MOVEMENT]

    public func advance(_ value: Double, by steps: Double) -> Double {
        let value = clamp(value)
        return switch progression {
        case _ where isEmpty || steps.isNaN || steps == 0: value
        case _ where steps.isInfinite: (steps < 0 ? admittedBounds?.lowerBound : admittedBounds?.upperBound) ?? value
        case .preferred(.some, snaps: true) where steps == steps.rounded(): nearestStop(to: stop(steps, from: value))
        case .preferred: travelling(from: value, by: steps)
        case .grid, .discrete: nearestStop(to: steps == steps.rounded() ? stop(steps, from: value) : travelling(from: value, by: steps))
        }
    }

    public func neighbor(of value: Double, by steps: Double, bypassingAttraction isBypassed: Bool = false) -> Double? {
        let next =
            switch progression {
            case .preferred where isBypassed: travelling(from: value, by: steps)
            case .preferred: advance(value, by: steps)
            case .grid, .discrete: advance(value, by: abs(steps) < 1 ? steps.rounded(.awayFromZero) : steps)
            }
        return !isEmpty && (steps > 0 && next > value || steps < 0 && next < value) ? next : nil
    }

    func travelling(from value: Double, by steps: Double) -> Double {
        let value = clamp(value)
        let place = coordinate(of: value)
        let target = place.isFinite && !steps.isNaN && (step != nil || choices != nil || position == .logarithmic) ? self.value(atIndex: place + steps) : value.addingProduct(steps, increment)
        return isEmpty || steps.isNaN ? value : clamp(steps.isFinite ? shortened(target, to: steps * increment, beside: value) : steps)
    }

    func isPassed(by value: Double, toward steps: Double) -> Bool { steps > 0 ? value > range.upperBound : value < range.lowerBound }

    func resting(at cursor: Double, from value: Double? = nil, factor: Double = 1, bypassingAttraction isBypassed: Bool? = nil) -> Double {
        let (cursor, isBypassed) = (clamp(cursor), isBypassed ?? (factor < 1))
        let snapped = snap(cursor, bypassingAttraction: isBypassed)
        let isExact = isRequired || !isBypassed && snaps && step != nil || snapped != cursor || isEndOrNeutral(cursor)
        let next = isExact ? snapped : clamp(rounded(cursor, to: increment * min(1, factor) / 10))
        return value.map { value in cursor < value ? min(value, next) : max(value, next) } ?? next
    }

    private func stop(_ steps: Double, from value: Double) -> Double {
        let isForward = steps > 0
        switch progression {
        case .discrete(let choices):
            let index = choices.indices.partitioningIndex { isForward ? choices[$0] > value : choices[$0] >= value }
            return choices[Int(min(max(Double(index) + steps - (isForward ? 1 : 0), 0), Double(choices.indices.upperBound - 1)))]
        case .preferred, .grid:
            let rule: FloatingPointRoundingRule = isForward ? .down : .up
            let index = coordinate(of: value).rounded(rule)
            let next = index.isFinite ? self.value(atIndex: index + steps) : gridStops(near: value, rounded: rule)(steps)
            return neutral.flatMap { mark in abs(steps) == 1 && (isForward ? value < mark && mark < next : next < mark && mark < value) ? mark : nil } ?? next
        }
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

    func ticks(along length: CGFloat, every spacing: CGFloat, includingAttractions: Bool = false) -> [Double] {
        Set(ticks(fitting: Int(exactly: room(along: length, every: max(1, spacing))) ?? .max) + (includingAttractions && !isEmpty ? attractions.filter(range.contains) : [])).sorted()
    }

    func marks(around value: Double, along length: CGFloat, every spacing: CGFloat) -> [(index: Double, value: Double)] {
        let (center, room) = (coordinate(of: value), room(along: length, every: spacing))
        let radius = (room / 2).rounded(.down) + 1
        let window = indexBounds.flatMap { bounds in
            center.isFinite ? bounds.upperBound - bounds.lowerBound <= room ? bounds : bounds.clamped(to: (center.rounded() - radius)...(center.rounded() + radius)) : nil
        }
        return window.flatMap { window in
            Int(exactly: window.upperBound - window.lowerBound).map { span in
                let marks = (0...span).compactMap { offset -> (index: Double, value: Double)? in
                    let index = window.lowerBound + Double(offset)
                    let mark = self.value(atIndex: index)
                    return range.contains(mark) ? (index, mark) : nil
                }
                return marks.chunked(on: \.value).compactMap { _, group in group.min { first, second in abs(first.index - center) < abs(second.index - center) } }
            }
        } ?? []
    }

    private func room(along length: CGFloat, every spacing: CGFloat) -> Double { Double(((length.nonnegativeFinite ?? 0) / (spacing.positiveFinite ?? 1)).rounded(.down)) }

    // --- [ROUNDING]

    func fractionDigits(for gap: Double) -> Int { Int(min(max(places(of: min(increment, gap)) + 1, 0), places(of: .leastNonzeroMagnitude))) }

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

extension UInt32 {
    fileprivate var setBits: some Sequence<Int> {
        sequence(state: self) { bits in
            let index = bits.trailingZeroBitCount
            bits &= bits &- 1
            return index < UInt32.bitWidth ? index : nil
        }
    }
}

extension ClosedRange<Double> {
    fileprivate var finite: Self {
        let limit = Double.greatestFiniteMagnitude
        return Swift.min(Swift.max(lowerBound, -limit), limit)...Swift.min(Swift.max(upperBound, -limit), limit)
    }
}
