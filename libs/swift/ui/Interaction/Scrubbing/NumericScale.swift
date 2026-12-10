import Algorithms
import Foundation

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
            guard value.isFinite, snapTolerance.isFinite, snapTolerance >= 0 else { return nil }
            self.value = value
            self.snapTolerance = snapTolerance
        }
    }

    private struct Grid: Equatable, Hashable, Sendable {
        let step: Double
        let lastIndex: Int?

        var indices: Range<Int>? {
            lastIndex.map { last in 0..<(last + 1) }
        }
    }

    // --- [STATE]

    public let bounds: Bounds
    public let snaps: Bool
    public let neutralDetent: NeutralDetent?
    private let grid: Grid?

    public var step: Double? { grid?.step }

    public var boundedRange: ClosedRange<Double>? {
        switch bounds {
            case .bounded(let range): range
            case .unbounded: nil
        }
    }

    public var span: Double? {
        boundedRange.map { range in range.upperBound - range.lowerBound }
    }

    private var origin: Double {
        boundedRange?.lowerBound ?? 0
    }

    public init?(
        bounds: Bounds = .unbounded,
        step: Double? = nil,
        snaps: Bool = true,
        neutralDetent: NeutralDetent? = nil,
    ) {
        guard step.map({ value in value.isFinite && value > 0 }) ?? true else { return nil }

        switch (bounds, step) {
            case (.bounded(let range), let step?):
                let rangeSpan = range.upperBound - range.lowerBound
                let lowerRes = range.lowerBound.nextUp - range.lowerBound
                let upperRes = range.upperBound - range.upperBound.nextDown
                let intervals = rangeSpan / step
                guard range.lowerBound.isFinite,
                    range.upperBound.isFinite,
                    rangeSpan.isFinite,
                    rangeSpan > 0,
                    neutralDetent.map({ detent in range.contains(detent.value) }) ?? true,
                    step >= max(lowerRes, upperRes),
                    intervals < 1 / Double.ulpOfOne,
                    let estimated = Int(exactly: intervals.rounded(.up))
                else { return nil }
                let lastIndex = (0..<(estimated + 1)).partitioningIndex { index in
                    range.lowerBound.addingProduct(Double(index), step) >= range.upperBound
                }
                grid = Grid(step: step, lastIndex: lastIndex)
            case (.bounded(let range), nil):
                let rangeSpan = range.upperBound - range.lowerBound
                guard range.lowerBound.isFinite,
                    range.upperBound.isFinite,
                    rangeSpan.isFinite,
                    rangeSpan > 0,
                    neutralDetent.map({ detent in range.contains(detent.value) }) ?? true
                else { return nil }
                grid = nil
            case (.unbounded, let step?):
                grid = Grid(step: step, lastIndex: nil)
            case (.unbounded, nil):
                grid = nil
        }

        self.bounds = bounds
        self.snaps = snaps
        self.neutralDetent = neutralDetent
    }

    public init?(
        in range: ClosedRange<Double>,
        step: Double? = nil,
        snaps: Bool = true,
        neutralDetent: NeutralDetent? = nil,
    ) {
        self.init(bounds: .bounded(range), step: step, snaps: snaps, neutralDetent: neutralDetent)
    }

    // --- [GRID]

    public func clamp(_ value: Double) -> Double {
        switch bounds {
            case .bounded(let range):
                value.isNaN ? range.lowerBound : min(max(value, range.lowerBound), range.upperBound)
            case .unbounded:
                value.isNaN ? 0 : min(max(value, -.greatestFiniteMagnitude), .greatestFiniteMagnitude)
        }
    }

    public func coordinate(of value: Double) -> Double? {
        guard let step else { return nil }
        let index = (value - origin) / step
        let resolution = min(value.nextUp - value, value - value.nextDown)
        return abs(index) <= 2 / Double.ulpOfOne && step >= resolution ? index : nil
    }

    public func tick(at index: Double) -> Double? {
        guard let grid else { return nil }
        switch bounds {
            case .bounded:
                guard let integer = Int(exactly: index), let indices = grid.indices, indices.contains(integer) else {
                    return nil
                }
                return stop(at: index, in: grid)
            case .unbounded:
                let value = index * grid.step
                return coordinate(of: value)?.rounded() == index ? value : nil
        }
    }

    public func nearestTick(to value: Double, moving sign: FloatingPointSign = .plus) -> Double? {
        let clamped = clamp(value)
        guard let grid else { return clamped }
        switch bounds {
            case .bounded:
                let (lower, upper) = neighbors(around: clamped, in: grid)
                return Self.nearestStop(to: clamped, lower: lower, upper: upper, moving: sign)
            case .unbounded:
                guard let coord = coordinate(of: clamped) else { return nil }
                let index = coord.rounded(.down)
                let lower = tick(at: index)
                let upper = tick(at: index + 1)
                guard let lower, let upper else { return lower ?? upper }
                return Self.nearestStop(to: clamped, lower: lower, upper: upper, moving: sign)
        }
    }

    public var displayTicks: [Double] {
        guard let grid, let indices = grid.indices, indices.count <= 25 else { return [] }
        return Array(indices.lazy.map { index in stop(at: Double(index), in: grid) }.uniqued())
    }

    // --- [ADJUSTMENT]

    public func snap(_ value: Double, moving sign: FloatingPointSign = .plus) -> Double {
        let clamped = clamp(value)
        if let neutralDetent, abs(clamped - neutralDetent.value) <= neutralDetent.snapTolerance {
            return neutralDetent.value
        }
        guard snaps else { return clamped }
        return nearestTick(to: clamped, moving: sign) ?? clamped
    }

    public func advance(_ value: Double, steps: Double, scaleMultiplier: Double = 1.0) -> Double {
        let clamped = clamp(value)
        let scaledSteps = steps * scaleMultiplier
        guard scaledSteps.isFinite, scaledSteps != 0 else { return clamped }

        guard snaps, let grid else {
            let increment: Double =
                switch (step, span) {
                    case (let explicit?, _): explicit
                    case (nil, let rangeSpan?): max(rangeSpan / 100, Double.leastNonzeroMagnitude)
                    case (nil, nil): 1.0
                }
            let next = clamp(clamped.addingProduct(scaledSteps, increment))
            return next == clamped ? clamp(scaledSteps > 0 ? clamped.nextUp : clamped.nextDown) : next
        }

        switch bounds {
            case .bounded:
                let increasing = scaledSteps > 0
                let index = firstStop(after: clamped, in: grid, strict: increasing)
                return stop(at: Double(increasing ? index - 1 : index) + scaledSteps, in: grid)
            case .unbounded:
                guard let coord = coordinate(of: clamped)?.rounded() else { return clamped }
                let anchor: Double =
                    switch tick(at: coord) {
                        case let mark? where scaledSteps > 0 && mark > clamped: coord - 1
                        case let mark? where scaledSteps < 0 && mark < clamped: coord + 1
                        default: coord
                    }
                return tick(at: anchor + scaledSteps) ?? clamped
        }
    }

    public func dragged(from start: Double, by steps: Double) -> Double? {
        guard let cursor = shifted(from: start, by: steps) else { return nil }
        return cursor == start ? start : selection(at: cursor, from: start, moving: steps.sign)
    }

    public func scrolled(
        value: Double,
        cursor: Double,
        by steps: Double,
        isPrecise: Bool,
    ) -> (value: Double, cursor: Double)? {
        let current = clamp(value)
        if let range = boundedRange,
            (steps > 0 && current == range.upperBound) || (steps < 0 && current == range.lowerBound)
        {
            return nil
        }
        if !isPrecise, steps == steps.rounded(.towardZero) {
            let next = advance(current, steps: steps)
            guard next != current else { return nil }
            return (next, next)
        }
        guard let nextCursor = shifted(from: cursor, by: steps),
            nextCursor != cursor,
            let next = selection(at: nextCursor, from: current, moving: steps.sign)
        else { return nil }
        return (next == current ? value : next, nextCursor)
    }

    // --- [FRACTIONS]

    public func fraction(_ value: Double) -> Double? {
        guard let range = boundedRange, let span else { return nil }
        return (clamp(value) - range.lowerBound) / span
    }

    public func value(atFraction fraction: Double) -> Double? {
        guard let range = boundedRange, let span, fraction.isFinite else { return nil }
        if fraction >= 1 { return range.upperBound }
        return clamp(range.lowerBound.addingProduct(max(fraction, 0), span))
    }

    // --- [INTERNALS]

    private func shifted(from start: Double, by steps: Double) -> Double? {
        guard steps.isFinite else { return nil }
        let increment = step ?? ((span ?? 100) / 100)
        let raw = start.addingProduct(steps, increment)
        switch bounds {
            case .bounded:
                return clamp(raw)
            case .unbounded:
                return raw.isFinite ? raw : nil
        }
    }

    private func selection(at cursor: Double, from start: Double, moving sign: FloatingPointSign) -> Double? {
        guard snaps, grid != nil else { return snap(cursor, moving: sign) }
        guard coordinate(of: start) != nil, let mark = nearestTick(to: cursor, moving: sign) else { return nil }
        let directed = sign == .plus ? max(start, mark) : min(start, mark)
        if let neutralDetent, abs(directed - neutralDetent.value) <= neutralDetent.snapTolerance {
            return neutralDetent.value
        }
        return directed
    }

    private static func nearestStop(to value: Double, lower: Double, upper: Double, moving sign: FloatingPointSign) -> Double {
        let down = abs(value - lower)
        let up = abs(upper - value)
        return down < up || (down == up && sign == .minus) ? lower : upper
    }

    private func neighbors(around bounded: Double, in grid: Grid) -> (lower: Double, upper: Double) {
        let index = firstStop(after: bounded, in: grid, strict: false)
        let upper = stop(at: Double(index), in: grid)
        let lower = upper == bounded ? upper : stop(at: Double(index - 1), in: grid)
        return (lower, upper)
    }

    private func firstStop(after value: Double, in grid: Grid, strict: Bool) -> Int {
        guard let indices = grid.indices else { return 0 }
        return indices.partitioningIndex { index in
            let point = stop(at: Double(index), in: grid)
            return point > value || (!strict && point == value)
        }
    }

    private func stop(at index: Double, in grid: Grid) -> Double {
        guard let range = boundedRange, let lastIndex = grid.lastIndex else {
            return origin.addingProduct(index, grid.step)
        }
        return index >= Double(lastIndex)
            ? range.upperBound
            : clamp(range.lowerBound.addingProduct(index, grid.step))
    }
}
