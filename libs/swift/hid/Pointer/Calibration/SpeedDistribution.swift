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

    public init(_ speeds: some Sequence<Double>) { self.speeds = speeds.filter(Range.nonnegative.contains).sorted() }

    public var maximum: Double? { speeds.last }

    public func quantile(_ share: Double) -> Double? { speeds.isEmpty || !share.isFinite ? nil : speeds[min(speeds.count - 1, Int((0...1).clamping(share) * Double(speeds.count)))] }

    public func bins(countSpeed: Double, wholeCounts: Int = 8, perDoubling: Int = 4) throws(PointerError) -> [Bin] {
        try Range.positive.check(countSpeed, Double(perDoubling))
        try Range.nonnegative.check(Double(wholeCounts))
        let coarse = (Double(wholeCounts) + 1) * countSpeed
        let divisions = Double(perDoubling)
        let origin = log2(coarse)
        func bin(_ speed: Double) -> Range<Double> {
            let linear = speed < coarse
            let index = linear ? (speed / countSpeed).rounded(.down) : ((log2(speed) - origin) * divisions).rounded(.down)
            func edge(_ position: Double) -> Double { linear ? position * countSpeed : coarse * exp2(position / divisions) }
            let position = edge(index) > speed ? index - 1 : edge(index + 1) <= speed ? index + 1 : index
            return min(speed, edge(position))..<max(speed.nextUp, edge(position + 1))
        }
        let groups = speeds.chunked(on: bin)
        let tallest = Double(groups.lazy.map { _, readings in readings.count }.max() ?? 1)
        return groups.map { range, readings in Bin(speeds: range, count: readings.count, share: Double(readings.count) / Double(speeds.count), height: Double(readings.count) / tallest) }
    }

    public static func stepRates(of reports: some Sequence<(count: Double, timestamp: Duration)>, merging window: Duration = .milliseconds(2), burst: Duration = .milliseconds(400)) -> [Double] {
        let reports = reports.filter { report in report.count.isFinite && report.count != 0 }
        let groups = sequence(state: reports[...]) { remaining in
            remaining.first.map { start in
                let group = remaining.dropFirst().prefix { report in report.count.sign == start.count.sign && report.timestamp >= start.timestamp && report.timestamp - start.timestamp < window }
                remaining.removeFirst(group.count + 1)
                return (count: group.reduce(start.count) { sum, report in sum + report.count }, timestamp: start.timestamp)
            }
        }
        let padded = chain([nil], chain(groups.lazy.map(Optional.some), [nil]))
        let intervals = padded.adjacentPairs().lazy.map { start, end in
            let gap: Duration? =
                switch (start, end) {
                case (let start?, let end?) where start.count.sign == end.count.sign && end.timestamp > start.timestamp: end.timestamp - start.timestamp
                default: nil
                }
            return (count: start?.count, gap: gap)
        }
        return intervals.adjacentPairs().compactMap { before, after in
            let interval = before.gap.map { gap in gap > burst ? min(gap, after.gap ?? gap) : gap } ?? after.gap
            return after.count.flatMap { count in interval.map { gap in abs(count) / (gap / .seconds(1)) } }
        }
    }
}
