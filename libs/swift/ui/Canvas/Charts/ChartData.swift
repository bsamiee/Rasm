internal import Algorithms
public import Charts
internal import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartSeries<Position: Plottable & Sendable>: Sendable {
    public struct Sample: Sendable {
        public let position: Position?
        public let value: Double?

        public init(_ position: Position, _ value: Double?) {
            let isFinite =
                switch position.primitivePlottable {
                case let number as any FloatingPoint: number.isFinite
                case let date as Date: date.timeIntervalSinceReferenceDate.isFinite
                default: true
                }
            self.position = isFinite ? position : nil
            self.value = isFinite && value?.isFinite == true ? value : nil
        }
    }

    public let id: Int?
    public let name: String
    public let samples: [Sample]
    public let style: ChartSeriesStyle

    public init(_ name: String, samples: [Sample], id: Int? = nil, style: ChartSeriesStyle = ChartSeriesStyle()) {
        self.name = name
        self.samples = samples
        self.id = id
        self.style = style
    }
}

extension ChartSeries.Sample: Equatable where Position: Equatable {}
extension ChartSeries: Equatable where Position: Equatable {}

public struct ChartData<Position: Plottable & Sendable>: ExpressibleByArrayLiteral, Sendable where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    struct Observation: Hashable, Sendable {
        let position: Position.PrimitivePlottable
        let offset: Double
        let value: Double
        let series: Int
        var run: Int
    }

    struct Series: Equatable, Sendable {
        let id: Int
        let name: String
        let style: ChartSeriesStyle
        fileprivate(set) var observations: [Observation] = []
        fileprivate var rises = true
        fileprivate var falls = true
        fileprivate var isInterrupted = true
    }

    struct LineMarks: Equatable {
        fileprivate(set) var lines: [Observation] = []
        fileprivate(set) var bridges: [Observation] = []
        fileprivate(set) var points: [Observation] = []

        var count: Int { lines.count + bridges.count + points.count }

        func spacing(over visible: ClosedRange<Double>?, across width: CGFloat) -> CGFloat? {
            let measured: (min: Double, max: Double)? = lines.lazy.map(\.offset).minAndMax()
            let extent: Double? = visible.map { visible in visible.upperBound - visible.lowerBound } ?? measured.map { ends in ends.max - ends.min }
            let steps: [Double] = lines.adjacentPairs().compactMap { earlier, later -> Double? in earlier.run == later.run ? abs(later.offset - earlier.offset) : nil }
            let step: Double? = steps.min()
            return step.flatMap { step in extent.flatMap { extent in extent > 0 ? CGFloat(step / extent) * width : nil } }
        }
    }

    private(set) var series: [Series] = []
    private(set) var supplied: OrderedSet<Position.PrimitivePlottable> = []
    private(set) var positions: OrderedSet<Position.PrimitivePlottable> = []
    private(set) var readings: [Position.PrimitivePlottable: [Observation]] = [:]
    private(set) var extremes: (min: Observation, max: Observation)?
    private(set) var smallestStep: Double?
    private var lastRun = 0

    public init(_ series: [ChartSeries<Position>] = []) {
        let reserved = Dictionary(series.enumerated().compactMap { index, item in item.id.map { id in (id, index) } }) { first, _ in first }
        let available = (0...).lazy.filter { id in reserved[id] == nil }
        self.series = zip(series.enumerated(), available).map { entry, fallback in
            Series(id: entry.element.id.flatMap { id in reserved[id] == entry.offset ? id : nil } ?? fallback, name: entry.element.name, style: entry.element.style)
        }
        series.enumerated().forEach { index, item in record(item.samples, at: index) }
        arrange()
    }

    public init(arrayLiteral series: ChartSeries<Position>...) { self.init(series) }

    static var isCategorical: Bool { Position.PrimitivePlottable.self == String.self }

    var observations: [Observation] { series.flatMap(\.observations) }

    var extent: ClosedRange<Position.PrimitivePlottable>? {
        switch (Self.isCategorical, positions.first, positions.last) {
        case (false, let first?, let last?) where first < last: first...last
        default: nil
        }
    }

    func offset(of position: Position.PrimitivePlottable) -> Double? {
        switch Self.isCategorical {
        case true: supplied.firstIndex(of: position).map(Double.init)
        case false: supplied.first.flatMap { origin in Self.distance(from: origin, to: position) }
        }
    }

    // --- [UPDATES]

    public mutating func append(_ samples: some Sequence<ChartSeries<Position>.Sample>, to id: Int) {
        switch series.firstIndex(where: { series in series.id == id }) {
        case let index?:
            let known = positions.count
            record(samples, at: index)
            arrange(after: known)
        case nil: ()
        }
    }

    private mutating func record(_ samples: some Sequence<ChartSeries<Position>.Sample>, at index: Int) {
        samples.forEach { sample in
            let position = sample.position?.primitivePlottable
            _ = position.map { position in supplied.append(position) }
            switch (position, position.flatMap(offset(of:)), sample.value) {
            case (let position?, let offset?, let value?):
                lastRun += series[index].isInterrupted ? 1 : 0
                let observation = Observation(position: position, offset: offset, value: value, series: series[index].id, run: lastRun)
                let last = series[index].observations.last?.offset
                series[index].rises = series[index].rises && last.map { last in last <= offset } != false
                series[index].falls = series[index].falls && last.map { last in last >= offset } != false
                series[index].isInterrupted = false
                series[index].observations.append(observation)
                readings[position, default: []].append(observation)
                extremes = extremes.map { held in (value < held.min.value ? observation : held.min, value > held.max.value ? observation : held.max) } ?? (observation, observation)
            default: series[index].isInterrupted = true
            }
        }
    }

    private mutating func arrange(after known: Int = 0) {
        let added = supplied[known...]
        let follows = Self.isCategorical || chain(positions.suffix(1), added).adjacentPairs().allSatisfy { earlier, later in earlier < later }
        positions = follows ? positions : []
        positions.append(contentsOf: follows ? Array(added) : supplied.sorted())
        let changed = positions[(follows ? max(0, known - 1) : 0)...]
        let steps = Self.isCategorical ? nil : changed.adjacentPairs().lazy.compactMap { earlier, later in Self.distance(from: earlier, to: later) }.min()
        smallestStep = follows ? [smallestStep, steps].compactMap(\.self).min() : steps
    }

    // --- [DISTANCE]

    static func distance(from start: Position.PrimitivePlottable, to end: Position.PrimitivePlottable) -> Double? {
        switch (start, end) {
        case (let start as Date, let end as Date): end.timeIntervalSince(start)
        case (let start as any BinaryFloatingPoint, let end as any BinaryFloatingPoint): Double(end) - Double(start)
        case (let start as any BinaryInteger, let end as any BinaryInteger): integerDistance(from: start, to: end)
        default: nil
        }
    }

    private static func integerDistance(from start: any BinaryInteger, to end: any BinaryInteger) -> Double {
        switch (Int128(exactly: start), Int128(exactly: end)) {
        case (let start?, let end?):
            let (difference, overflows) = end.subtractingReportingOverflow(start)
            return overflows ? Double(end) - Double(start) : Double(difference)
        default: return Double(end) - Double(start)
        }
    }

    private static func moved<Number: BinaryInteger>(integer: Number, by offset: Double) -> Number? { Number(exactly: (Double(integer) + offset).rounded()) }

    private static func moved<Number: BinaryFloatingPoint>(number: Number, by offset: Double) -> Number { Number(Double(number) + offset) }

    func position(at offset: Double) -> Position.PrimitivePlottable? {
        switch supplied.first {
        case let date as Date: date.addingTimeInterval(offset) as? Position.PrimitivePlottable
        case let integer as any BinaryInteger: Self.moved(integer: integer, by: offset) as? Position.PrimitivePlottable
        case let number as any BinaryFloatingPoint: Self.moved(number: number, by: offset) as? Position.PrimitivePlottable
        default: nil
        }
    }
}

extension ChartData: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.series == rhs.series && lhs.supplied == rhs.supplied } }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartData {
    var names: OrderedDictionary<Int, String> { OrderedDictionary(uniqueKeysWithValues: series.lazy.filter { series in !series.observations.isEmpty }.map { series in (series.id, series.name) }) }

    func symbols(differentiatesWithoutColor: Bool) -> [Int: ChartSeriesStyle.Symbol] {
        Dictionary(
            uniqueKeysWithValues: zip(series, ChartSeriesStyle.Symbol.allCases.cycled()).compactMap { series, cue in
                (series.style.symbol ?? (differentiatesWithoutColor ? cue : nil)).map { symbol in (series.id, symbol) }
            })
    }

    func table(positions: String, series: String, values: String) -> [[String]] {
        func text(_ position: Position.PrimitivePlottable) -> String {
            switch position {
            case let date as Date: date.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true))
            default: String(describing: position)
            }
        }
        let rows = self.series.lazy.flatMap { series in series.observations.lazy.map { observation in [text(observation.position), series.name, String(describing: observation.value)] } }
        return [[positions, series, values]] + rows
    }

    func nearest(to offset: Double) -> Position.PrimitivePlottable? {
        let index = positions.partitioningIndex { held in self.offset(of: held).map { held in held >= offset } ?? false }
        return positions[max(0, index - 1)..<min(positions.count, index + 1)].min { lhs, rhs in abs((self.offset(of: lhs) ?? 0) - offset) < abs((self.offset(of: rhs) ?? 0) - offset) }
    }

    func scrollWidth(spacing: CGFloat, limit: CGFloat) -> CGFloat? {
        let steps: Double? =
            switch (Self.isCategorical, positions.first, positions.last) {
            case (true, _, _): positions.count > 1 ? Double(positions.count) : nil
            case (false, let first?, let last?): Self.distance(from: first, to: last).flatMap { span in smallestStep.map { step in span / step } }
            default: nil
            }
        return steps.flatMap { steps in steps > 0 && spacing > 0 ? min(limit, CGFloat(steps) * spacing) : nil }
    }

    func lineMarks(in visible: ClosedRange<Double>?, columns: Int, neighbors: Int = 1, marksExtremes: Bool = false) -> LineMarks {
        let notable = (marksExtremes ? [extremes?.min, extremes?.max] : []).compactMap(\.self).filter { mark in visible?.contains(mark.offset) != false }
        return series.reduce(into: LineMarks()) { marks, series in
            let kept = series.thinned(in: visible, columns: max(1, columns), neighbors: neighbors)
            let runs = kept.chunked { earlier, later in series.observations[earlier].run == series.observations[later].run }
            let (isolated, connected) = runs.partitioned { run in run.count > 1 }
            marks.lines += connected.joined().map { index in series.observations[index] }
            marks.points += OrderedSet(chain(isolated.joined().map { index in series.observations[index] }, notable.filter { mark in mark.series == series.id }))
            marks.bridges += kept.adjacentPairs().flatMap { earlier, later -> [Observation] in
                var (start, end) = (series.observations[earlier], series.observations[later])
                let isBridge = later == earlier + 1 && start.run != end.run
                start.run = end.run
                return isBridge ? [start, end] : []
            }
        }
    }
}

extension ChartData.Series {
    fileprivate func thinned(in visible: ClosedRange<Double>?, columns: Int, neighbors: Int) -> [Int] {
        let candidates = visible.map { visible in indices(in: visible, neighbors: neighbors) } ?? Array(observations.indices)
        let extent = visible.map { visible in [visible.lowerBound, visible.upperBound] } ?? [observations.first, observations.last].compactMap { end in end?.offset }.sorted()
        let width = extent.last.map { last in last - extent[0] } ?? 0
        func column(of place: Int, _ index: Int) -> Int {
            switch (rises || falls) && width > 0 {
            case true: Int(min(Double(columns), max(-1, ((observations[index].offset - extent[0]) / width * Double(columns)).rounded(.down))))
            case false: place * columns / candidates.count
            }
        }
        return switch candidates.count {
        case ...(4 * columns): candidates
        default:
            candidates.enumerated().chunked(on: column).flatMap { _, held in
                let indices = held.map(\.element)
                let ends = indices.minAndMax { lhs, rhs in observations[lhs].value < observations[rhs].value }
                return Set([indices.first, ends?.min, ends?.max, indices.last].compactMap(\.self)).sorted()
            }
        }
    }

    private func indices(in visible: ClosedRange<Double>, neighbors: Int) -> [Int] {
        let first = observations.partitioningIndex { held in rises ? held.offset >= visible.lowerBound : held.offset <= visible.upperBound }
        let last = observations.partitioningIndex { held in rises ? held.offset > visible.upperBound : held.offset < visible.lowerBound }
        return switch rises || falls {
        case true: Array(max(0, first - neighbors)..<min(observations.count, last + neighbors))
        case false:
            observations.indices.filter { index in
                let nearby = observations[max(0, index - neighbors)...min(observations.count - 1, index + neighbors)]
                return nearby.lazy.map(\.offset).minAndMax().map { low, high in low <= visible.upperBound && high >= visible.lowerBound } ?? false
            }
        }
    }
}
