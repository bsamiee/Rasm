internal import Algorithms
internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerCalibration: Equatable, Sendable {
    public struct Resolutions: Equatable, Sendable {
        private enum Stops: Equatable, Sendable {
            case grid(origin: Int, step: Int)
            case listed([Int])

            subscript(index: Int) -> Int {
                switch self {
                case .grid(let origin, let step): origin + index * step
                case .listed(let stops): stops[index]
                }
            }

            func position(_ value: Int, after: Bool = false) -> Int {
                switch self {
                case .listed(let stops): return stops.partitioningIndex { stop in after ? stop > value : stop >= value }
                case .grid(let origin, _) where value < origin: return 0
                case .grid(let origin, let step):
                    let (index, remainder) = (value - origin).quotientAndRemainder(dividingBy: step)
                    return after || remainder != 0 ? index + 1 : index
                }
            }
        }

        private let stops: Stops
        private let extent: ClosedRange<Int>
        private var positions: Range<Int>

        public init(_ range: ClosedRange<Int>, step: Int) throws(PointerError) {
            try Range.positive.check(Double(range.lowerBound), Double(step))
            stops = .grid(origin: range.lowerBound, step: step)
            let last = (range.upperBound - range.lowerBound) / step
            extent = range.lowerBound...stops[last]
            positions = 0..<(last + 1)
        }

        public init(_ stops: [Int]) throws(PointerError) {
            let misplaced = chain(CollectionOfOne(0), stops).adjacentPairs().first { lower, upper in lower >= upper }
            try PointerError.require(!stops.isEmpty && misplaced == nil, .invalidQuantity(Double(misplaced?.1 ?? 0)))
            self.stops = .listed(stops)
            extent = stops[0]...stops[stops.count - 1]
            positions = stops.indices
        }

        public func restricted(to bounds: ClosedRange<Int>) -> Self? {
            var result = self
            result.positions = (stops.position(bounds.lowerBound)..<stops.position(bounds.upperBound, after: true)).clamped(to: positions)
            return result.positions.isEmpty ? nil : result
        }

        public func nearest(to value: Double) throws(PointerError) -> Int {
            try Range.finite.check(value)
            let extent = Double(stops[positions.lowerBound])...Double(stops[positions.upperBound - 1])
            return try PointerError.require(neighbor(of: extent.clamping(value)), or: .invalidQuantity(value))
        }

        fileprivate func neighbor(of value: Double) -> Int? {
            let upper = stops.position(min(Int(exactly: value.rounded(.up)) ?? extent.upperBound, extent.upperBound))
            let lower = Double(stops[upper]) == value ? upper : upper - 1
            let within = Double(extent.lowerBound)...Double(extent.upperBound) ~= value
            let neighbors = (lower...upper).lazy.filter(positions.contains).map { stops[$0] }
            return within ? neighbors.min { left, right in (abs(Double(left) - value), -left) < (abs(Double(right) - value), -right) } : nil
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

    public var countSpeed: Double {
        get throws(PointerError) {
            let speed = try PointerError.require(reportRate, or: .missingInterval) * (Self.millimetersPerInch / (10 * Double(dpi)))
            try Range.positive.check(speed)
            return speed
        }
    }

    public static func measure(_ counts: SIMD2<Int64>, horizontal: Self, vertical: Self, elapsed: Duration?) throws(PointerError) -> (millimeters: SIMD2<Double>, centimetersPerSecond: Double?) {
        let travel = SIMD2<Double>(counts) * millimetersPerInch / SIMD2(Double(horizontal.dpi), Double(vertical.dpi))
        let seconds = try elapsed?.forward.secondCount
        return (travel, seconds.flatMap { seconds in seconds > 0 ? hypot(travel.x, travel.y) / (10 * seconds) : nil })
    }

    public func resolution(forCountSpeed speed: Double) throws(PointerError) -> Double {
        try Range.positive.check(speed)
        return try (countSpeed * (Double(dpi) / speed)).finite
    }

    public func gain(pointsPerCount: Double) -> Double? { pointsPerMillimeter.map { density in pointsPerCount * Double(dpi) / (Self.millimetersPerInch * density) } }
    public func pointsPerCount(forGain gain: Double) -> Double? { pointsPerMillimeter.map { density in gain * Self.millimetersPerInch * density / Double(dpi) } }

    // --- [READINGS]

    public func reading(at speed: Double, using transfer: PointerTransfer) throws(PointerError) -> Reading { try response(at: speed, using: transfer)(transfer.curve) }

    private func response(at speed: Double, using transfer: PointerTransfer) throws(PointerError) -> (AccelerationCurve) throws(PointerError) -> Reading {
        try Range.nonnegative.check(speed)
        let counts = try speed / countSpeed
        let correction = try transfer.correction(over: reportRate.map { rate in 1 / rate })
        let (count, samples) = PointerTransfer.wholeReports(counts) { count in transfer.input(for: count, correction: correction) }
        let whole = try PointerError.require(Int(exactly: count), or: .unrepresentable(counts))
        let scale = transfer.pointsPerCount
        return { curve throws(PointerError) in
            let first = curve.gain(at: samples[0].input, scale: scale)
            let pointsPerCount = try samples.dropFirst().reduce(first * samples[0].share) { sum, report in sum + report.share * curve.gain(at: report.input, scale: scale) }.finite
            return Reading(
                counts: max(1, counts), isLimit: counts < 1, wholeCount: whole, wholePoints: try (count * first).finite, pointsPerCount: pointsPerCount, gain: gain(pointsPerCount: pointsPerCount),
                pixelsPerCount: backingScale.map { scale in pointsPerCount * scale }, skipsPixels: backingScale.map { scale in abs(first) * scale > 1 })
        }
    }

    public func ticks(in speeds: ClosedRange<Double>) throws(PointerError) -> [(count: Int, speed: Double)] {
        try Range.nonnegative.check(speeds.lowerBound, speeds.upperBound)
        let unit = try countSpeed
        return try Self.wholes(in: speeds.lowerBound / unit...speeds.upperBound / unit).map { count in (count, Double(count) * unit) }
    }

    public func guides(pixelsPerCount range: ClosedRange<Double> = 0.25...4) throws(PointerError) -> [(pixelsPerCount: Double, gain: Double)] {
        try Range.positive.check(range.lowerBound, range.upperBound)
        let reciprocals = try Self.wholes(in: 1 / range.upperBound...1 / range.lowerBound).reversed().prefix { $0 > 1 }.map { 1 / Double($0) }
        let values = try reciprocals + Self.wholes(in: range).map { Double($0) }
        return values.compactMap { pixels in backingScale.flatMap { scale in gain(pointsPerCount: pixels / scale) }.map { gain in (pixels, gain) } }
    }

    private static func wholes(in range: ClosedRange<Double>) throws(PointerError) -> Range<Int> {
        let end = try PointerError.require(Int(exactly: range.upperBound.rounded(.down)), or: .unrepresentable(range.upperBound))
        let start = try PointerError.require(Int(exactly: max(1, range.lowerBound.rounded(.up))), or: .unrepresentable(range.lowerBound))
        return start..<(end + 1)
    }

    // --- [SELECTION]

    public func matching(pointsPerCount: Double, pixelsPerCount: Double, in resolutions: Resolutions) throws(PointerError) -> (dpi: Int, pointsPerCount: Double)? {
        try Range.positive.check(pointsPerCount, pixelsPerCount)
        return backingScale.flatMap { scale in resolutions.neighbor(of: Double(dpi) * pointsPerCount * scale / pixelsPerCount).map { dpi in (dpi, pixelsPerCount / scale) } }
    }

    public func index(
        in table: AccelerationTable, matchingPointsPerCount target: Double, at speed: Double, through transfer: PointerTransfer, allowed: ClosedRange<Double>, current: Double
    ) throws(PointerError) -> (accepted: AccelerationCurve.Selection, encoded: AccelerationCurve.Selection) {
        try Range.finite.check(target, current)
        try Range.nonnegative.check(speed, allowed.lowerBound, allowed.upperBound)
        let evaluate = try response(at: speed, using: transfer)
        let word = 1 / Double.fixedPointScale
        let select = { (bounds: [Double], beside: (Double) -> [Double], choices: (Double) -> [Double]) throws(PointerError) -> AccelerationCurve.Selection in
            let edges = Set((bounds + table.rows.flatMap { row in beside(row.index) }).filter(allowed.contains)).sorted()
            let samples = try edges.map { index throws(PointerError) in (index: index, value: try evaluate(.table(table, index: index)).pointsPerCount) }
            let solutions = samples.adjacentPairs().flatMap { start, end in
                let span = start.index...end.index
                let distance = end.index - start.index
                let delta = end.value - start.value
                let root = delta == 0 ? current : start.index + (target - start.value) / delta * distance
                return choices(span.clamping(root)).filter(span.contains).map { index in (index: index, value: start.value + (index - start.index) / distance * delta) }
            }
            let readings = chain(samples, solutions).lazy.map { index, value in AccelerationCurve.Selection(index: index, reading: value) }
            return try AccelerationCurve.selection(among: readings, nearest: target, current: current, by: .difference)
        }
        let upper = min(allowed.upperBound, Double(Int32.max) * word)
        try PointerError.require(allowed.lowerBound <= upper, .infeasible)
        let words = [(allowed.lowerBound / word).rounded(.up) * word, (upper / word).rounded(.down) * word]
        return (
            try select([allowed.lowerBound, allowed.upperBound], { index in [index.nextDown, index, index.nextUp] }, { index in [index] }),
            try select(words, { index in [index - word, index, index + word].filter { $0 <= upper } }, { index in [(index / word).rounded(.down) * word, (index / word).rounded(.up) * word] })
        )
    }
}
