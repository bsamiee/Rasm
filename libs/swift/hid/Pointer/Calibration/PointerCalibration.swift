internal import Algorithms
internal import Encoding
internal import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerCalibration: Equatable, Sendable {
    public struct Resolutions: Equatable, Sendable {
        private let stops: [Int]
        private let positions: Range<Int>

        public init(_ range: ClosedRange<Int>, step: Int) throws(PointerError) {
            try Range.positive.check(Double(step))
            try self.init(Array(stride(from: range.lowerBound, through: range.upperBound, by: step)))
        }

        public init(_ stops: [Int]) throws(PointerError) {
            let misplaced = chain(CollectionOfOne(0), stops).adjacentPairs().first { lower, upper in lower >= upper }
            try PointerError.require(!stops.isEmpty && misplaced == nil, .invalidQuantity(Double(misplaced?.1 ?? 0)))
            self.init(stops: stops, positions: stops.indices)
        }

        private init(stops: [Int], positions: Range<Int>) { (self.stops, self.positions) = (stops, positions) }

        public func restricted(to bounds: ClosedRange<Int>) -> Self? {
            let first = stops.partitioningIndex { stop in stop >= bounds.lowerBound }
            let end = stops.partitioningIndex { stop in stop > bounds.upperBound }
            let remaining = (first..<end).clamped(to: positions)
            return remaining.isEmpty ? nil : Self(stops: stops, positions: remaining)
        }

        public func nearest(to value: Double) throws(PointerError) -> Int {
            let extent = Double(stops[positions.lowerBound])...Double(stops[positions.upperBound - 1])
            return try PointerError.require(neighbor(of: extent.clamping(value)), or: .invalidQuantity(value))
        }

        fileprivate func neighbor(of value: Double) -> Int? {
            let upper = stops.partitioningIndex { stop in Double(stop) >= value }
            let neighbors = [upper - 1, upper].filter(positions.contains).map { position in stops[position] }
            let isWithin = Double(stops[0])...Double(stops[stops.count - 1]) ~= value
            return isWithin ? neighbors.min { left, right in (abs(Double(left) - value), -left) < (abs(Double(right) - value), -right) } : nil
        }
    }

    public struct Reading: Equatable, Sendable {
        public let counts: Double
        public let isLimit: Bool
        public let wholeCount: Int
        public let wholePoints: Double
        public let pointsPerCount: Double
        public let gain: Double?
        public let pixelsPerCount: Double?
        public let skipsPixels: Bool?

        public var points: Double { pointsPerCount * counts }
    }

    private static let millimetersPerInch = 25.4

    public let dpi: Int
    public let reportRate: Double?
    public let pointsPerMillimeter: Double?
    public let backingScale: Double?

    public init(dpi: Int, reportRate: Double? = nil, pointsPerMillimeter: Double? = nil, backingScale: Double? = nil) throws(PointerError) {
        try Range.positive.check(Double(dpi), reportRate, pointsPerMillimeter, backingScale)
        (self.dpi, self.reportRate, self.pointsPerMillimeter, self.backingScale) = (dpi, reportRate, pointsPerMillimeter, backingScale)
    }

    // --- [MEASUREMENT]

    public static func measure(
        _ counts: SIMD2<Int64>, horizontal: Self, vertical: Self, elapsed: Duration?
    ) throws(PointerError) -> (millimeters: SIMD2<Double>, centimetersPerSecond: Double?) {
        let travel = SIMD2<Double>(counts) * millimetersPerInch / SIMD2(Double(horizontal.dpi), Double(vertical.dpi))
        let seconds = try elapsed?.forward.secondCount
        return (travel, seconds.flatMap { seconds in seconds > 0 ? hypot(travel.x, travel.y) / (10 * seconds) : nil })
    }

    public var countSpeed: Double { get throws(PointerError) { try PointerError.require(reportRate, or: .missingInterval) * Self.millimetersPerInch / Double(10 * dpi) } }

    public func resolution(forCountSpeed speed: Double) throws(PointerError) -> Double {
        try Range.positive.check(speed)
        return try countSpeed * Double(dpi) / speed
    }

    public func gain(pointsPerCount: Double) -> Double? { pointsPerMillimeter.map { density in pointsPerCount * Double(dpi) / (Self.millimetersPerInch * density) } }

    public func pointsPerCount(forGain gain: Double) -> Double? { pointsPerMillimeter.map { density in gain * Self.millimetersPerInch * density / Double(dpi) } }

    // --- [READINGS]

    public func reading(at speed: Double, using transfer: PointerTransfer) throws(PointerError) -> Reading {
        try Range.nonnegative.check(speed)
        let counts = try speed / countSpeed
        let correction = try transfer.correction(over: reportRate.map { rate in 1 / rate })
        let reports = PointerTransfer.wholeReports(counts).map { count, share in (count: count, share: share, pointsPerCount: transfer.pointsPerCount(for: count, correction: correction)) }
        let pointsPerCount = try reports.reduce(0.0) { sum, report in sum + report.share * report.pointsPerCount }.finite
        let whole = reports[0]
        return Reading(
            counts: max(1, counts), isLimit: counts < 1, wholeCount: try PointerError.require(Int(exactly: whole.count), or: .unrepresentable(whole.count)),
            wholePoints: whole.count * whole.pointsPerCount, pointsPerCount: pointsPerCount, gain: gain(pointsPerCount: pointsPerCount),
            pixelsPerCount: backingScale.map { scale in pointsPerCount * scale }, skipsPixels: backingScale.map { scale in abs(whole.pointsPerCount) * scale > 1 })
    }

    public func ticks(in speeds: ClosedRange<Double>) throws(PointerError) -> [(count: Int, speed: Double)] {
        let unit = try countSpeed
        return Self.wholes(in: speeds.lowerBound / unit...speeds.upperBound / unit).map { count in (Int(count), count * unit) }
    }

    public func guides(pixelsPerCount range: ClosedRange<Double> = 0.25...4) throws(PointerError) -> [(pixelsPerCount: Double, gain: Double)] {
        try Range.positive.check(range.lowerBound, range.upperBound)
        let reciprocals = Self.wholes(in: 1 / range.upperBound...1 / range.lowerBound).filter { count in count > 1 }.reversed().map { count in 1 / count }
        return (reciprocals + Self.wholes(in: range)).compactMap { pixels in backingScale.flatMap { scale in gain(pointsPerCount: pixels / scale) }.map { gain in (pixels, gain) } }
    }

    private static func wholes(in range: ClosedRange<Double>) -> [Double] { Array(stride(from: max(1, range.lowerBound.rounded(.up)), through: range.upperBound, by: 1)) }

    // --- [SELECTION]

    public func matching(pointsPerCount: Double, pixelsPerCount: Double, in resolutions: Resolutions) throws(PointerError) -> (dpi: Int, pointsPerCount: Double)? {
        try Range.positive.check(pointsPerCount, pixelsPerCount)
        return backingScale.flatMap { scale in resolutions.neighbor(of: Double(dpi) * pointsPerCount * scale / pixelsPerCount).map { dpi in (dpi, pixelsPerCount / scale) } }
    }

    public func index(
        in table: AccelerationTable, matchingPointsPerCount target: Double, at speed: Double, through transfer: PointerTransfer, allowed: ClosedRange<Double>, current: Double
    ) throws(PointerError) -> (accepted: AccelerationCurve.Selection, encoded: AccelerationCurve.Selection) {
        try Range.finite.check(target)
        let output = { (index: Double) throws(PointerError) -> Double in
            var candidate = transfer
            candidate.curve = try .table(table, index: index)
            return try reading(at: speed, using: candidate).pointsPerCount
        }
        let word = 1 / Double.fixedPointScale
        let select = { (bounds: [Double], beside: (Double) -> [Double], choices: (Double) -> [Double]) throws(PointerError) -> AccelerationCurve.Selection in
            let edges = Set((bounds + table.rows.flatMap { row in beside(row.index) }).filter(allowed.contains)).sorted()
            let solutions = try edges.adjacentPairs().map { low, high throws(PointerError) in
                let (start, end) = try (output(low), output(high))
                return choices((low...high).clamping(start == end ? current : low + (target - start) / (end - start) * (high - low)))
            }
            return try AccelerationCurve.selection(among: edges + solutions.joined(), nearest: target, current: current, by: .difference, reading: output)
        }
        let words = [(allowed.lowerBound / word).rounded(.up) * word, (allowed.upperBound / word).rounded(.down) * word]
        return (
            try select([allowed.lowerBound, allowed.upperBound], { index in [index.nextDown, index, index.nextUp] }, { index in [index] }),
            try select(words, { index in [index - word, index, index + word] }, { index in [(index / word).rounded(.down) * word, (index / word).rounded(.up) * word] })
        )
    }
}
