internal import Algorithms
internal import Darwin

// --- [TYPES] ---------------------------------------------------------------------------

public struct SpeedDistribution: Equatable, Sendable {
    public struct Bin: Equatable, Sendable {
        public let speeds: Range<Double>
        public let count: Int
        public let share: Double
        public let height: Double
    }

    private let speeds: [Double]

    public init(_ speeds: some Sequence<Double>) { self.speeds = speeds.lazy.filter(Range.nonnegative.contains).sorted() }

    public var maximum: Double? { speeds.last }

    public func quantile(_ share: Double) -> Double? {
        let rank = (0...1).clamping(share) * Double(speeds.count)
        return speeds.isEmpty || !share.isFinite ? nil : speeds[min(speeds.count - 1, Int(rank))]
    }

    public func bins(countSpeed: Double, wholeCounts: Int = 8, perDoubling: Int = 4) throws(PointerError) -> [Bin] {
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
        let groups = speeds.chunked(on: bin)
        let tallest = Double(groups.lazy.map { _, readings in readings.count }.max() ?? 0)
        let total = Double(speeds.count)
        return groups.map { range, readings in
            let count = Double(readings.count)
            return Bin(speeds: range, count: readings.count, share: count / total, height: count / tallest)
        }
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
