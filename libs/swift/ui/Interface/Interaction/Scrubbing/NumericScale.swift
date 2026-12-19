internal import Algorithms
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct NumericScale: Equatable, Hashable, Sendable {
    // --- [TYPES]

    public enum Bounds: Equatable, Hashable, Sendable {
        case bounded(ClosedRange<Double>)
        case unbounded
    }

    public struct NeutralDetent: Equatable, Hashable, Sendable {
        public let value: Double
        public let snapTolerance: Double

        public init?(value: Double, snapTolerance: Double = 0) {
            switch snapTolerance {
            case 0... where value.isFinite && snapTolerance.isFinite: (self.value, self.snapTolerance) = (value, snapTolerance)
            default: return nil
            }
        }

        fileprivate func snap(_ candidate: Double) -> Double? { abs(candidate - value) <= snapTolerance ? value : nil }
    }

    private struct Grid: Equatable, Hashable, Sendable {
        let step: Double
        let lastIndex: Int?

        var indices: Range<Int>? { lastIndex.map { 0..<($0 + 1) } }
    }

    // --- [STATE]

    public let snaps: Bool
    public let neutralDetent: NeutralDetent?
    private let domain: Bounds
    private let grid: Grid?
    private let restriction: ClosedRange<Double>?

    public var bounds: Bounds { restriction.map(Bounds.bounded) ?? domain }
    public var step: Double? { grid?.step }

    public var boundedRange: ClosedRange<Double>? {
        switch bounds {
        case .bounded(let range): range
        case .unbounded: nil
        }
    }

    public var span: Double? { boundedRange.map { range in range.upperBound - range.lowerBound } }

    private var domainRange: ClosedRange<Double>? {
        switch domain {
        case .bounded(let range): range
        case .unbounded: nil
        }
    }

    var origin: Double { domainRange?.lowerBound ?? 0 }
    var hasBoundedDomain: Bool { domainRange != nil }

    var increment: Double { step ?? domainRange.map { max(($0.upperBound - $0.lowerBound) / 100, .leastNonzeroMagnitude) } ?? 1 }

    public init?(bounds: Bounds = .unbounded, step: Double? = nil, snaps: Bool = true, neutralDetent: NeutralDetent? = nil) {
        let selectedGrid: Grid?
        switch (bounds, step) {
        case (_, let step?) where !step.isFinite || step <= 0: return nil
        case (.unbounded, _): selectedGrid = step.map { Grid(step: $0, lastIndex: nil) }
        case (.bounded(let range), _):
            let span = range.upperBound - range.lowerBound
            let valid = range.lowerBound.isFinite && range.upperBound.isFinite && span.isFinite && span > 0 && (neutralDetent.map { detent in range.contains(detent.value) } ?? true)
            switch (valid, step) {
            case (false, _): return nil
            case (true, nil): selectedGrid = nil
            case (true, let step?):
                let intervals = span / step
                let resolution = max(range.lowerBound.nextUp - range.lowerBound, range.upperBound - range.upperBound.nextDown)
                switch (step >= resolution && intervals < 1 / Double.ulpOfOne, Int(exactly: intervals.rounded(.up))) {
                case (true, let estimate?):
                    let last = (0..<(estimate + 1)).partitioningIndex { range.lowerBound.addingProduct(Double($0), step) >= range.upperBound }
                    selectedGrid = Grid(step: step, lastIndex: last)
                default: return nil
                }
            }
        }

        self.init(domain: bounds, grid: selectedGrid, restriction: nil, snaps: snaps, neutralDetent: neutralDetent)
    }

    public init?(in range: ClosedRange<Double>, step: Double? = nil, snaps: Bool = true, neutralDetent: NeutralDetent? = nil) {
        self.init(bounds: .bounded(range), step: step, snaps: snaps, neutralDetent: neutralDetent)
    }

    private init(domain: Bounds, grid: Grid?, restriction: ClosedRange<Double>?, snaps: Bool, neutralDetent: NeutralDetent?) {
        self.domain = domain
        self.grid = grid
        self.restriction = restriction
        self.snaps = snaps
        self.neutralDetent = neutralDetent
    }

    func restricted(to limits: ClosedRange<Double>?) -> Self? {
        switch limits {
        case nil: return self
        case let limits?:
            let minimum = max(limits.lowerBound, boundedRange?.lowerBound ?? -.greatestFiniteMagnitude)
            let maximum = min(limits.upperBound, boundedRange?.upperBound ?? .greatestFiniteMagnitude)
            return (minimum <= maximum ? minimum...maximum : nil).flatMap { range in
                let detent = neutralDetent.flatMap { range.contains($0.value) ? $0 : nil }
                let restricted = Self(domain: domain, grid: grid, restriction: range, snaps: snaps, neutralDetent: detent)
                return restricted.project(0, within: nil).map { _ in restricted }
            }
        }
    }

    // --- [GRID]

    public func clamp(_ value: Double) -> Double {
        switch bounds {
        case .bounded(let range): value.isNaN ? range.lowerBound : min(max(value, range.lowerBound), range.upperBound)
        case .unbounded: value.isNaN ? 0 : min(max(value, -Double.greatestFiniteMagnitude), Double.greatestFiniteMagnitude)
        }
    }

    public func coordinate(of value: Double) -> Double? {
        step.flatMap { step in
            let index = (value - origin) / step
            let resolution = min(value.nextUp - value, value - value.nextDown)
            return abs(index) <= 2 / Double.ulpOfOne && step >= resolution ? index : nil
        }
    }

    public func tick(at index: Double) -> Double? {
        grid.flatMap { grid in
            switch domain {
            case .bounded:
                let valid = Int(exactly: index).map { grid.indices?.contains($0) == true } == true
                return valid ? stop(at: index, in: grid) : nil
            case .unbounded:
                let value = index * grid.step
                return coordinate(of: value)?.rounded() == index ? value : nil
            }
        }
    }

    public func nearestTick(to value: Double, moving sign: FloatingPointSign = .plus) -> Double? {
        let bounded = clamp(value)
        return switch (domain, grid, restriction) {
        case (_, nil, _): bounded
        case (_, let grid?, let limits?): nearestTick(to: bounded, within: limits, in: grid, moving: sign)
        case (.bounded, let grid?, nil): nearestStop(to: bounded, between: neighbors(around: bounded, in: grid), moving: sign)
        case (.unbounded, .some, nil):
            coordinate(of: bounded).flatMap { coordinate in
                let index = coordinate.rounded(.down)
                switch (tick(at: index), tick(at: index + 1)) {
                case (let lower?, let upper?): return nearestStop(to: bounded, between: (lower, upper), moving: sign)
                case (nil, let upper): return upper
                case (let lower, nil): return lower
                }
            }
        }
    }

    public func ticks(fitting count: Int) -> [Double] {
        switch (grid, grid?.indices, restriction) {
        case (let grid?, let indices?, _) where count > 0:
            let first = restriction.map { firstStop(after: $0.lowerBound, in: grid, strict: false) } ?? indices.lowerBound
            let end = restriction.map { firstStop(after: $0.upperBound, in: grid, strict: true) } ?? indices.upperBound
            return end - first <= count ? (first..<end).map { stop(at: Double($0), in: grid) } : []
        case (let grid?, nil, let limits?) where count > 0:
            let resolution = 2 / Double.ulpOfOne
            let start = max(-resolution, (limits.lowerBound / grid.step).rounded(.down))
            let end = min(resolution, (limits.upperBound / grid.step).rounded(.up))
            let first = start * grid.step < limits.lowerBound ? start + 1 : start
            let last = end * grid.step > limits.upperBound ? end - 1 : end
            return switch (Int(exactly: first), Int(exactly: last)) {
            case (let lower?, let upper?) where lower <= upper && last - first < Double(count):
                (lower...upper).compactMap { index in tick(at: Double(index)).flatMap { limits.contains($0) ? $0 : nil } }
            default: []
            }
        default: return []
        }
    }

    func formatted(_ value: Double, as style: FloatingPointFormatStyle<Double>) -> String {
        let current = clamp(value)
        let formatted = current.formatted(style)
        let distinguishesSteps = [-1.0, 1.0].allSatisfy { direction in
            let adjacent = advance(current, steps: direction)
            return adjacent == current || adjacent.formatted(style) != formatted
        }
        return distinguishesSteps ? formatted : current.formatted(style.precision(.significantDigits(1...17)))
    }

    // --- [ADJUSTMENT]

    public func snap(_ value: Double, moving sign: FloatingPointSign = .plus) -> Double {
        let bounded = clamp(value)
        return neutralDetent?.snap(bounded) ?? (snaps ? nearestTick(to: bounded, moving: sign) ?? bounded : bounded)
    }

    func project(_ value: Double, within limits: ClosedRange<Double>?, moving sign: FloatingPointSign = .plus, snapping: Bool = true) -> Double? {
        let minimum = max(limits?.lowerBound ?? -.infinity, boundedRange?.lowerBound ?? -.infinity)
        let maximum = min(limits?.upperBound ?? .infinity, boundedRange?.upperBound ?? .infinity)
        switch (limits ?? restriction, minimum <= maximum && minimum < .infinity && maximum > -.infinity) {
        case (nil, _): return snapping ? snap(value, moving: sign) : clamp(value)
        case (.some, false): return nil
        case (.some, true):
            let bounds = minimum...maximum
            let candidate = min(max(clamp(value), minimum), maximum)
            let detent = snapping ? neutralDetent.flatMap { detent in bounds.contains(detent.value) ? detent : nil } : nil
            let projected = snapping && snaps ? grid.map { nearestTick(to: candidate, within: bounds, in: $0, moving: sign) } ?? candidate : candidate
            return detent?.snap(candidate) ?? projected ?? detent?.value
        }
    }

    private func nearestTick(to value: Double, within limits: ClosedRange<Double>, in grid: Grid, moving sign: FloatingPointSign) -> Double? {
        switch domain {
        case .bounded:
            let first = firstStop(after: limits.lowerBound, in: grid, strict: false)
            let last = firstStop(after: limits.upperBound, in: grid, strict: true) - 1
            let index = firstStop(after: value, in: grid, strict: false)
            return (first <= last ? first...last : nil).map { permitted in
                let lower = stop(at: Double(min(max(index - 1, permitted.lowerBound), permitted.upperBound)), in: grid)
                let upper = stop(at: Double(min(max(index, permitted.lowerBound), permitted.upperBound)), in: grid)
                return nearestStop(to: value, between: (lower, upper), moving: sign)
            }
        case .unbounded:
            let coordinate = coordinate(of: value)
            let neighbors = coordinate.map { index in [index.rounded(.down), index.rounded(.up)] } ?? []
            let allowed = neighbors.compactMap(tick(at:)).filter(limits.contains)
            return allowed.min { left, right in (abs(value - left), sign == .plus ? -left : left) < (abs(value - right), sign == .plus ? -right : right) }
        }
    }

    public func advance(_ value: Double, steps: Double, scaleMultiplier: Double = 1) -> Double {
        let bounded = clamp(value)
        let scaled = steps * scaleMultiplier
        let movesBetweenTicks = snaps && abs(scaleMultiplier) >= 1 && scaled == scaled.rounded(.towardZero)
        switch (scaled.isFinite && scaled != 0, movesBetweenTicks ? grid : nil) {
        case (false, _): return bounded
        case (true, nil): return advancedContinuously(from: bounded, by: scaled)
        case (true, let grid?):
            let candidate = advancedOnGrid(from: bounded, by: scaled, in: grid)
            let next = restriction.map { range in nearestTick(to: clamp(candidate), within: range, in: grid, moving: scaled.sign) ?? neutralDetent?.value ?? bounded } ?? candidate
            return scaled > 0 ? max(bounded, next) : min(bounded, next)
        }
    }

    public func dragged(from start: Double, by steps: Double, precision: ScrubPrecision = .standard) -> Double? {
        shifted(from: start, by: steps).flatMap { cursor in cursor == start || precision == .fine ? cursor : selection(at: cursor, from: start, moving: steps.sign) }
    }

    public func scrolled(value: Double, cursor: Double, by steps: Double, isPrecise: Bool, precision: ScrubPrecision = .standard) -> (value: Double, cursor: Double)? {
        let current = clamp(value)
        let atLimit = boundedRange.map { range in (steps > 0 && current == range.upperBound) || (steps < 0 && current == range.lowerBound) } == true
        return switch (atLimit || !steps.isFinite || steps == 0, precision, isPrecise || steps != steps.rounded(.towardZero)) {
        case (true, _, _): nil
        case (false, .fine, _): shifted(from: current, by: steps).flatMap { $0 == current ? nil : ($0, $0) }
        case (false, _, false): advancingScroll(from: current, by: steps)
        case (false, _, true):
            shifted(from: cursor, by: steps).flatMap { next in next == cursor ? nil : selection(at: next, from: current, moving: steps.sign).map { ($0 == current ? value : $0, next) } }
        }
    }

    // --- [FRACTIONS]

    public func fraction(_ value: Double) -> Double? {
        switch (boundedRange, span) {
        case (let range?, let span?) where span > 0 && span.isFinite: (clamp(value) - range.lowerBound) / span
        default: nil
        }
    }

    public func value(atFraction fraction: Double) -> Double? {
        switch (boundedRange, span, fraction) {
        case (let range?, _, let fraction) where fraction.isFinite && fraction >= 1: range.upperBound
        case (let range?, let span?, let fraction) where fraction.isFinite && span.isFinite: clamp(range.lowerBound.addingProduct(max(fraction, 0), span))
        default: nil
        }
    }

    // --- [PROJECTION]

    private func advancedContinuously(from value: Double, by steps: Double) -> Double {
        let next = clamp(value.addingProduct(steps, increment))
        return next == value ? clamp(steps > 0 ? value.nextUp : value.nextDown) : next
    }

    private func advancedOnGrid(from value: Double, by steps: Double, in grid: Grid) -> Double {
        switch domain {
        case .bounded:
            let increasing = steps > 0
            let index = firstStop(after: value, in: grid, strict: increasing)
            return stop(at: Double(increasing ? index - 1 : index) + steps, in: grid)
        case .unbounded:
            return coordinate(of: value).flatMap { coordinate in
                let rounded = coordinate.rounded()
                let start =
                    switch tick(at: rounded) {
                    case let mark? where steps > 0 && mark > value: rounded - 1
                    case let mark? where steps < 0 && mark < value: rounded + 1
                    default: rounded
                    }
                return tick(at: start + steps)
            } ?? value
        }
    }

    private func advancingScroll(from value: Double, by steps: Double) -> (value: Double, cursor: Double)? {
        let next = advance(value, steps: steps)
        return next == value ? nil : (next, next)
    }

    private func shifted(from start: Double, by steps: Double) -> Double? {
        let candidate = start.addingProduct(steps, increment)
        return switch (steps.isFinite, bounds) {
        case (false, _): nil
        case (true, .bounded): clamp(candidate)
        case (true, .unbounded): candidate.isFinite ? candidate : nil
        }
    }

    private func selection(at cursor: Double, from start: Double, moving sign: FloatingPointSign) -> Double? {
        switch (snaps && grid != nil, coordinate(of: start)) {
        case (false, _): snap(cursor, moving: sign)
        case (true, nil): nil
        case (true, .some):
            (nearestTick(to: cursor, moving: sign) ?? neutralDetent?.value).map { mark in
                let directed = sign == .plus ? max(start, mark) : min(start, mark)
                return neutralDetent?.snap(directed) ?? directed
            }
        }
    }

    private func nearestStop(to value: Double, between bounds: (lower: Double, upper: Double), moving sign: FloatingPointSign) -> Double {
        let down = abs(value - bounds.lower)
        let up = abs(bounds.upper - value)
        return down < up || (down == up && sign == .minus) ? bounds.lower : bounds.upper
    }

    private func neighbors(around value: Double, in grid: Grid) -> (lower: Double, upper: Double) {
        let index = firstStop(after: value, in: grid, strict: false)
        let upper = stop(at: Double(index), in: grid)
        return (upper == value ? upper : stop(at: Double(index - 1), in: grid), upper)
    }

    private func firstStop(after value: Double, in grid: Grid, strict: Bool) -> Int {
        grid.indices?.partitioningIndex { index in
            let point = stop(at: Double(index), in: grid)
            return point > value || (!strict && point == value)
        } ?? 0
    }

    private func stop(at index: Double, in grid: Grid) -> Double {
        switch (domainRange, grid.lastIndex) {
        case (let range?, let last?) where index >= Double(last): range.upperBound
        case (.some, .some): origin.addingProduct(max(0, index), grid.step)
        default: origin.addingProduct(index, grid.step)
        }
    }
}
