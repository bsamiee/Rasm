internal import Algorithms
internal import Darwin
internal import Encoding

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

    public func quantile(_ share: Double) -> Double? { speeds.isEmpty ? nil : speeds[min(speeds.count - 1, Int((0...1).clamping(share) * Double(speeds.count)))] }

    public func bins(countSpeed: Double, wholeCounts: Int = 8, perDoubling: Int = 4) throws(PointerError) -> [Bin] {
        try Range.positive.check(countSpeed, Double(perDoubling))
        try Range.nonnegative.check(Double(wholeCounts))
        let unit = countSpeed * (1 - 4 * Double.ulpOfOne)
        let coarse = Double(wholeCounts + 1) * unit
        let steps = Int(log2(max(1, (maximum ?? 0) / coarse)) * Double(perDoubling)) + 1
        let edges: [Double] = (0...wholeCounts).map { count in Double(count) * unit } + (0...steps).map { step in coarse * exp2(Double(step) / Double(perDoubling)) }
        let positions = edges.map { edge in speeds.partitioningIndex { speed in speed >= edge } }
        let counts = positions.adjacentPairs().map { start, end in end - start }
        let tallest = Double(max(1, counts.max() ?? 1))
        return zip(edges.adjacentPairs(), counts).filter { _, count in count > 0 }.map { span, count in
            Bin(speeds: span.0..<span.1, count: count, share: Double(count) / Double(speeds.count), height: Double(count) / tallest)
        }
    }

    public static func stepRates(
        of reports: some Sequence<(count: Double, timestamp: Duration)>, merging window: Duration = .milliseconds(2), burst: Duration = .milliseconds(400)
    ) -> [Double] {
        let groups = reports.filter { report in report.count != 0 }.reduce(into: [(count: Double, timestamp: Duration)]()) { groups, report in
            let open = groups.last.flatMap { group in group.count.sign == report.count.sign && report.timestamp - group.timestamp < window ? group : nil }
            groups.removeLast(open == nil ? 0 : 1)
            groups.append((report.count + (open?.count ?? 0), open?.timestamp ?? report.timestamp))
        }
        let gaps: [Duration?] = groups.adjacentPairs().map { start, end in start.count.sign == end.count.sign && end.timestamp > start.timestamp ? end.timestamp - start.timestamp : nil }
        return zip(groups, ([nil] + gaps + [nil]).adjacentPairs()).compactMap { group, neighbors in
            let available = [neighbors.0, neighbors.1].compactMap(\.self)
            return (available.first { gap in gap <= burst } ?? available.min()).map { gap in abs(group.count) / (gap / .seconds(1)) }
        }
    }
}
