internal import Algorithms
internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct PointerCalibration: Codable, Equatable, Sendable {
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
            let first = stops[positions.lowerBound]
            let below = value < 0 || (Int(exactly: value.rounded(.down)) ?? Int.max) < first
            return neighbor(of: value) ?? (below ? first : stops[positions.upperBound - 1])
        }

        fileprivate func neighbor(of value: Double) -> Int? {
            let floor = value.rounded(.down)
            switch Int(exactly: floor) {
            case let target? where extent.contains(target) && (target < extent.upperBound || floor == value):
                let lower = stops.position(target, after: true) - 1
                let upper = floor == value && stops[lower] == target ? lower : lower + 1
                let low = positions.contains(lower) ? stops[lower] : nil
                let high = positions.contains(upper) ? stops[upper] : nil
                switch (low, high) {
                case (let low?, let high?): return Double((high - target) - (target - low)) <= 2 * (value - floor) ? high : low
                default: return low ?? high
                }
            default: return nil
            }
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

    public let dpi: Double
    public let reportRate: Double?
    public let pointsPerMillimeter: Double?
    public let backingScale: Double?

    public init(dpi: Double, reportRate: Double? = nil, pointsPerMillimeter: Double? = nil, backingScale: Double? = nil) throws(PointerError) {
        try Range.positive.check(dpi, reportRate, pointsPerMillimeter, backingScale)
        (self.dpi, self.reportRate, self.pointsPerMillimeter, self.backingScale) = (dpi, reportRate, pointsPerMillimeter, backingScale)
    }

    public init(dpi: some BinaryInteger, reportRate: Double? = nil, pointsPerMillimeter: Double? = nil, backingScale: Double? = nil) throws(PointerError) {
        try self.init(dpi: PointerError.require(Double(exactly: dpi), or: .unrepresentable(Double(dpi))), reportRate: reportRate, pointsPerMillimeter: pointsPerMillimeter, backingScale: backingScale)
    }

    public init(from decoder: any Decoder) throws(any Error) {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(
            dpi: fields.decode(Double.self, forKey: .dpi), reportRate: fields.decodeIfPresent(Double.self, forKey: .reportRate),
            pointsPerMillimeter: fields.decodeIfPresent(Double.self, forKey: .pointsPerMillimeter), backingScale: fields.decodeIfPresent(Double.self, forKey: .backingScale))
    }

    // --- [MEASUREMENT]

    public static func reportRate(from gaps: some Sequence<Duration>) -> Double? {
        let moving = gaps.lazy.filter { $0 > .zero }.sorted()
        func interval(_ index: Int) -> UInt128 { UInt128(moving[index].attoseconds) }
        return moving.isEmpty ? nil : Double(Duration.seconds(2).attoseconds) / Double(interval((moving.count - 1) / 2) + interval(moving.count / 2))
    }

    public var countSpeed: Double { get throws(PointerError) { try countScale(dividedBy: dpi) } }

    public static func measure(_ counts: SIMD2<Int64>, horizontal: Self, vertical: Self, elapsed: Duration?) throws(PointerError) -> (millimeters: SIMD2<Double>, centimetersPerSecond: Double?) {
        let travel = SIMD2<Double>(counts) * millimetersPerInch / SIMD2(horizontal.dpi, vertical.dpi)
        let interval = try elapsed?.forward
        let speed = interval.flatMap { gap in gap > .zero ? hypot(travel.x / 10, travel.y / 10) / (gap / .seconds(1)) : nil }
        return try (SIMD2(travel.x.finite, travel.y.finite), speed?.finite)
    }

    public func resolution(forCountSpeed speed: Double) throws(PointerError) -> Double {
        try Range.positive.check(speed)
        return try countScale(dividedBy: speed)
    }

    private func countScale(dividedBy value: Double) throws(PointerError) -> Double {
        let result = try PointerError.require(reportRate, or: .missingInterval).scaled(by: Self.millimetersPerInch / 10, dividedBy: value)
        try Range.positive.check(result)
        return result
    }

    private var density: (points: Double, counts: Double)? {
        pointsPerMillimeter.map { density in
            let pointsPerInch = density * Self.millimetersPerInch
            return pointsPerInch.isFinite ? (pointsPerInch, dpi) : (density, dpi / Self.millimetersPerInch)
        }
    }

    public func gain(pointsPerCount: Double) -> Double? { density.map { pointsPerCount.scaled(by: $0.counts, dividedBy: $0.points) } }
    public func pointsPerCount(forGain gain: Double) -> Double? { density.map { gain.scaled(by: $0.points, dividedBy: $0.counts) } }

    // --- [READINGS]

    public func reading(at speed: Double, using transfer: PointerTransfer) throws(PointerError) -> Reading {
        let (counts, whole, reports) = try samples(at: speed, using: transfer)
        let (first, average) = reports.gains(using: transfer.curve, scale: transfer.pointsPerCount)
        let distance = max(1, counts)
        try PointerError.require((average * distance).isFinite, .unsupportedDomain)
        return try Reading(
            counts: distance, isLimit: counts < 1, wholeCount: whole, wholePoints: (reports.whole * first).finite, pointsPerCount: average, gain: gain(pointsPerCount: average)?.finite,
            pixelsPerCount: backingScale.map { scale in average * scale }?.finite, skipsPixels: backingScale.map { scale in abs(first) * scale > 1 })
    }

    private func samples(at speed: Double, using transfer: PointerTransfer) throws(PointerError) -> (counts: Double, whole: Int, reports: PointerTransfer.Reports) {
        try Range.nonnegative.check(speed)
        let counts = try Self.counts(at: speed, unit: countSpeed)
        let correction = try transfer.correction(over: reportRate.map { rate in 1 / rate })
        let reports = try transfer.reports(for: counts, correction: correction)
        let whole = try PointerError.require(Int(exactly: reports.whole), or: .unrepresentable(counts))
        return (counts, whole, reports)
    }

    static func counts(at speed: Double, unit: Double) -> Double { position(speed / unit) { speed - $0 * unit } }

    private static func position(_ quotient: Double, difference: (Double) -> Double) -> Double {
        let nearest = quotient.rounded()
        return switch difference(nearest) {
        case 0: nearest
        case ..<0: min(quotient, nearest.nextDown)
        default: max(quotient, nearest.nextUp)
        }
    }

    public func ticks(in speeds: ClosedRange<Double>) throws(PointerError) -> [(count: Int, speed: Double)] {
        try Range.nonnegative.check(speeds.lowerBound, speeds.upperBound)
        let unit = try countSpeed
        let counts = try Self.wholes(in: Self.counts(at: speeds.lowerBound, unit: unit)...Self.counts(at: speeds.upperBound, unit: unit))
        let capacity = Int.max / MemoryLayout<(Int, Double)>.stride
        try PointerError.require(counts.count <= capacity, .capacity(capacity))
        return counts.map { count in (count, Double(count) * unit) }
    }

    public func guides(pixelsPerCount range: ClosedRange<Double> = 0.25...4) throws(PointerError) -> [(pixelsPerCount: Double, gain: Double)] {
        try Range.positive.check(range.lowerBound, range.upperBound)
        switch (backingScale, density) {
        case (let scale?, let density?):
            func denominator(_ pixels: Double) -> Double { Self.position(1 / pixels) { 1 / $0 - pixels } }
            let denominators = try Self.wholes(in: denominator(range.upperBound)...denominator(range.lowerBound)).drop { $0 == 1 }
            let integers = try Self.wholes(in: range)
            let capacity = Int.max / MemoryLayout<(Double, Double)>.stride
            try PointerError.require(denominators.count <= capacity - integers.count, .capacity(capacity))
            let reciprocals = denominators.reversed().lazy.map { 1 / Double($0) }
            return try chain(reciprocals, integers.lazy.map { Double($0) }).map { pixels throws(PointerError) in
                (pixels, try (pixels / scale).scaled(by: density.counts, dividedBy: density.points).finite)
            }
        default: return []
        }
    }

    private static func wholes(in range: ClosedRange<Double>) throws(PointerError) -> Range<Int> {
        let end = try PointerError.require(Int(exactly: range.upperBound.rounded(.down)), or: .unrepresentable(range.upperBound))
        let start = try PointerError.require(Int(exactly: max(1, range.lowerBound.rounded(.up))), or: .unrepresentable(range.lowerBound))
        return start..<(end + 1)
    }

    // --- [SELECTION]

    public func matching(pointsPerCount: Double, pixelsPerCount: Double, in resolutions: Resolutions) throws(PointerError) -> (dpi: Int, pointsPerCount: Double)? {
        try Range.positive.check(pointsPerCount, pixelsPerCount)
        return try backingScale.flatMap { scale throws(PointerError) in
            let requested = pixelsPerCount / scale
            try PointerError.require(Range.positive.contains(requested), .unsupportedDomain)
            return resolutions.neighbor(of: dpi.scaled(by: pointsPerCount, dividedBy: requested)).map { ($0, requested) }
        }
    }

    public func index(
        in table: AccelerationTable, matchingPointsPerCount target: Double, at speed: Double, through transfer: PointerTransfer, allowed: ClosedRange<Double>, current: Double
    ) throws(PointerError) -> (accepted: AccelerationCurve.Selection, encoded: AccelerationCurve.Selection) {
        try Range.finite.check(target, current)
        try Range.nonnegative.check(allowed.lowerBound, allowed.upperBound)
        let reports = try samples(at: speed, using: transfer).reports
        let scale = transfer.pointsPerCount
        func sample(_ index: Double) throws(PointerError) -> AccelerationCurve.Selection {
            let curve = try AccelerationCurve.table(table, index: index)
            return try .init(index: index, reading: reports.gains(using: curve, scale: scale).average.finite)
        }
        func best(_ candidates: some Sequence<AccelerationCurve.Selection>) throws(PointerError) -> AccelerationCurve.Selection {
            try AccelerationCurve.selection(among: candidates, nearest: target, current: current, by: .difference)
        }
        let grid = Double.fixedPointScale
        let first = allowed.lowerBound.fixedPoint(.up)
        let last = min(allowed.upperBound, Double.fixedPointRange.upperBound).fixedPoint(.down)
        try PointerError.require(first <= last, .infeasible)
        let limits = [allowed.lowerBound, allowed.upperBound, allowed.clamping(current), first, last]
        let boundaries = table.rows.lazy.flatMap { row in [row.index.nextDown, row.index, row.index.nextUp] }.filter(allowed.contains)
        let edges = try Set(limits).union(boundaries).sorted().map(sample)
        let roots = edges.adjacentPairs().lazy.filter { start, end in start.index.nextUp < end.index && min(start.reading, end.reading) < target && target < max(start.reading, end.reading) }.map {
            start, end in
            let (a, b) = (start.reading, end.reading)
            let factor = (b - a).isFinite ? 1.0 : 0.5
            let delta = b * factor - a * factor
            let low = target * factor - a * factor
            let high = b * factor - target * factor
            let span = end.index - start.index
            let index = abs(low) < abs(high) ? start.index.addingProduct(span, low / delta) : end.index.addingProduct(-span, high / delta)
            return (start.index...end.index).clamping(index)
        }
        let candidates = try edges + roots.map(sample)
        let gridSamples = candidates.lazy.filter { Int32(exactly: $0.index * grid) != nil }
        let words = candidates.lazy.flatMap { candidate in [candidate.index.fixedPoint(.down), candidate.index.fixedPoint(.up)] }.filter((first...last).contains)
        let missing = Set(words).subtracting(gridSamples.map(\.index))
        return try (best(candidates), best(chain(gridSamples, missing.map(sample))))
    }
}
