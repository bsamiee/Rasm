internal import Algorithms
internal import Darwin
internal import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

public struct SpeedDistribution: Equatable, Sendable {
    public struct Bin: Codable, Equatable, Sendable {
        public let speeds: Range<Double>
        public let count: Int
        public let share: Double
        public let height: Double
    }

    public struct Summary: Codable, Equatable, Sendable {
        public struct Quantile: Codable, Equatable, Sendable {
            public let rank: Double
            public let value: Double
        }

        public let samples: Int
        public let quantiles: [Quantile]
        public let bins: [Bin]
    }

    public struct Fit: Codable, Equatable, Sendable {
        public let samples: Int
        public let bins: Int
        public let parameters: ParametricCurve
        public let maximumError: Double
        public let squaredError: Double
    }

    public static let precisionShares = 0.1...0.75
    public static let travelShares = 0.9...1

    @usableFromInline static let spacing = (wholeCounts: 8, perDoubling: 4)
    private let speeds: [Double]

    public init(_ speeds: some Sequence<Double>) { self.speeds = speeds.lazy.filter(Range.nonnegative.contains).sorted() }

    public var maximum: Double? { speeds.last }

    public func quantile(_ share: Double) -> Double? {
        let rank = (0...1).clamping(share) * Double(speeds.count)
        return speeds.isEmpty || !share.isFinite ? nil : speeds[min(speeds.count - 1, Int(rank))]
    }

    public var median: Double? { quantile(0.5) }

    public func speeds(within shares: ClosedRange<Double>) -> ClosedRange<Double>? { quantile(shares.lowerBound).flatMap { low in quantile(shares.upperBound).map { high in low...high } } }

    public func summary(
        countSpeed: Double, quantiles: some Collection<Double>, wholeCounts: Int = Self.spacing.wholeCounts, perDoubling: Int = Self.spacing.perDoubling
    ) throws(PointerError) -> Summary {
        try quantiles.first { !(0...1).contains($0) }.map(PointerError.invalidQuantity)?.raise()
        let estimates = quantiles.compactMap { rank in quantile(rank).map { Summary.Quantile(rank: rank, value: $0) } }
        return try Summary(samples: speeds.count, quantiles: estimates, bins: bins(countSpeed: countSpeed, wholeCounts: wholeCounts, perDoubling: perDoubling))
    }

    public func fit(
        _ calibration: CurveCalibration, wholeCounts: Int = Self.spacing.wholeCounts, perDoubling: Int = Self.spacing.perDoubling, rises: [CurveCalibration.Rise] = CurveCalibration.Rise.allCases,
        value: (Double) throws(PointerError) -> Double
    ) throws(PointerError) -> Fit {
        let groups = try groups(countSpeed: calibration.slow, wholeCounts: wholeCounts, perDoubling: perDoubling)
        try PointerError.require(groups.count > 1, .infeasible)
        let samples = try groups.map { _, readings throws(PointerError) in
            let speed = readings[readings.startIndex + readings.count / 2]
            return try (speed: speed, value: value(speed), weight: Double(readings.count))
        }
        let fitted = try calibration.fitting(low: value(calibration.slow), samples: samples, knees: samples.map(\.speed), rises: rises)
        return try Fit(samples: speeds.count, bins: groups.count, parameters: fitted.projection.encoded(), maximumError: fitted.maximumError, squaredError: fitted.squaredError)
    }

    public func bins(countSpeed: Double, wholeCounts: Int = Self.spacing.wholeCounts, perDoubling: Int = Self.spacing.perDoubling) throws(PointerError) -> [Bin] {
        let groups = try groups(countSpeed: countSpeed, wholeCounts: wholeCounts, perDoubling: perDoubling)
        let tallest = Double(groups.lazy.map { _, readings in readings.count }.max() ?? 0)
        let total = Double(speeds.count)
        return groups.map { range, readings in
            let count = Double(readings.count)
            return Bin(speeds: range, count: readings.count, share: count / total, height: count / tallest)
        }
    }

    private func groups(countSpeed: Double, wholeCounts: Int, perDoubling: Int) throws(PointerError) -> [(Range<Double>, ArraySlice<Double>)] {
        try Range.positive.check(countSpeed, Double(perDoubling))
        try Range.nonnegative.check(Double(wholeCounts))
        let coarse = (Double(wholeCounts) + 1) * countSpeed
        let divisions = Double(perDoubling)
        func bin(_ speed: Double) -> Range<Double> {
            func interval(at position: Double, edge: (Double) -> Double) -> Range<Double> {
                let index = position.rounded(.down)
                let lower = edge(index)
                let upper = edge(index + 1)
                return switch speed {
                case ..<lower: min(speed, edge(index - 1))..<lower
                case upper...: upper..<max(speed.nextUp, edge(index + 2))
                default: lower..<upper
                }
            }
            switch speed {
            case ..<coarse: return interval(at: speed / countSpeed) { $0 * countSpeed }
            default:
                let exponent = speed.exponent - (speed.significand < coarse.significand ? 1 : 0)
                let base = Double(sign: .plus, exponent: exponent, significand: coarse.significand)
                return interval(at: log2(speed / base) * divisions) { base * exp2($0 / divisions) }
            }
        }
        return speeds.chunked(on: bin)
    }

    public static func stepRates(of reports: some Sequence<(count: Double, timestamp: Duration)>, merging window: Duration = .milliseconds(2), burst: Duration = .milliseconds(400)) -> [Double] {
        let reports = reports.lazy.filter { $0.count.isFinite && $0.count != 0 }.sorted { first, second in first.timestamp < second.timestamp }
        let window = UInt128(clamping: window.attoseconds)
        let burst = UInt128(clamping: burst.attoseconds)
        func gap(_ start: Duration, _ end: Duration) -> UInt128 { UInt128(bitPattern: end.attoseconds &- start.attoseconds) }
        let groups = sequence(state: reports[...]) { remaining in
            remaining.popFirst().map { start in
                let group = remaining.prefix { report in report.count.sign == start.count.sign && gap(start.timestamp, report.timestamp) < window }
                remaining.removeFirst(group.count)
                return (count: group.reduce(start.count) { sum, report in sum + report.count }, timestamp: start.timestamp)
            }
        }
        let boundary = CollectionOfOne<(count: Double, timestamp: Duration)?>(nil)
        let padded = chain(boundary, chain(groups.lazy.map(Optional.some), boundary))
        let intervals = padded.adjacentPairs().lazy.map { start, end -> (count: Double?, gap: UInt128?) in
            switch (start, end) {
            case (let start?, let end?) where start.count.sign == end.count.sign && end.timestamp > start.timestamp: (start.count, gap(start.timestamp, end.timestamp))
            default: (start?.count, nil)
            }
        }
        return intervals.adjacentPairs().compactMap { before, after -> Double? in
            let interval: UInt128? =
                switch (before.gap, after.gap) {
                case (let previous?, let next?) where previous > burst: min(previous, next)
                case (let previous, let next): previous ?? next
                }
            switch (after.count, interval) {
            case (let count?, let gap?):
                let rate = abs(count) * (Double(Duration.seconds(1).attoseconds) / Double(gap))
                return Range.positive.contains(rate) ? rate : nil
            default: return nil
            }
        }
    }
}
