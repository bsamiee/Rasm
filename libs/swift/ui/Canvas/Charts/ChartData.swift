internal import Algorithms
public import Charts
internal import Foundation
internal import OrderedCollections
internal import SwiftUI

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
        fileprivate(set) var gaps: [Int?: [Position.PrimitivePlottable]] = [:]
        fileprivate var rises = true
        fileprivate var falls = true
        fileprivate var currentRun: Int?
    }

    struct Bar: Equatable, Sendable {
        let observation: Observation
        let across: ClosedRange<Double>
        let along: ClosedRange<Double>
        let slot: Int
        fileprivate let origin: Double

        var start: Double { origin + across.lowerBound }
        var end: Double { origin + across.upperBound }
        var startDate: Date { Date(timeIntervalSinceReferenceDate: start) }
        var endDate: Date { Date(timeIntervalSinceReferenceDate: end) }
        var center: Double { (start + end) / 2 }
        var centerDate: Date { Date(timeIntervalSinceReferenceDate: center) }
        var low: Double { along.lowerBound }
        var high: Double { along.upperBound }
        var middle: Double { (low + high) / 2 }
    }

    struct LineMarks: Equatable {
        let lines: [Observation]
        let bridges: [Observation]
        let points: [Observation]

        func spacing(over visible: ClosedRange<Double>?, across width: CGFloat) -> CGFloat? {
            let bounds: (min: Double, max: Double)? = visible.map { (min: $0.lowerBound, max: $0.upperBound) } ?? lines.lazy.map(\.offset).minAndMax()
            let extent: Double? = bounds.map { $0.max - $0.min }
            return switch extent {
            case let span? where span > 0:
                lines.adjacentPairs().lazy.filter { earlier, later in earlier.run == later.run }.map { earlier, later in abs(later.offset - earlier.offset) }.min().map { CGFloat($0 / span) * width }
            default: nil
            }
        }
    }

    private(set) var series: [Series] = []
    private(set) var supplied: OrderedSet<Position.PrimitivePlottable> = []
    private(set) var positions: OrderedSet<Position.PrimitivePlottable> = []
    private(set) var readings: [Position.PrimitivePlottable: [Observation]] = [:]
    private(set) var missingSeries: [Position.PrimitivePlottable: [Int]] = [:]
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
    static var isDated: Bool { Position.PrimitivePlottable.self == Date.self }

    var isOrdered: Bool { series.allSatisfy { series in series.rises || series.falls } }

    private var origin: Double {
        switch supplied.first {
        case let date as Date: date.timeIntervalSinceReferenceDate
        case let number as any BinaryFloatingPoint: Double(number)
        case let number as any BinaryInteger: Double(number)
        default: 0
        }
    }

    var observations: [Observation] { series.flatMap(\.observations) }

    var extent: ClosedRange<Position.PrimitivePlottable>? {
        switch (Self.isCategorical, positions.first, positions.last) {
        case (false, let first?, let last?) where first < last: first...last
        default: nil
        }
    }

    var offsetRange: ClosedRange<Double>? {
        switch (positions.first.flatMap(offset(of:)), positions.last.flatMap(offset(of:))) {
        case (let first?, let last?) where first.isFinite && last.isFinite: first...last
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
        switch series.firstIndex(where: { $0.id == id }) {
        case let index?:
            let known = positions.count
            record(samples, at: index)
            arrange(after: known)
        case nil: return
        }
    }

    private mutating func record(_ samples: some Sequence<ChartSeries<Position>.Sample>, at index: Int) {
        samples.forEach { sample in
            let position = sample.position?.primitivePlottable
            let offset = position.flatMap { position in
                supplied.append(position)
                return offset(of: position)
            }
            switch (position, offset, sample.value) {
            case (let position?, let offset?, let value?):
                let run = series[index].currentRun ?? (lastRun + 1)
                lastRun = max(lastRun, run)
                let observation = Observation(position: position, offset: offset, value: value, series: series[index].id, run: run)
                let last = series[index].observations.last?.offset
                series[index].rises = series[index].rises && last.map { last in last <= offset } != false
                series[index].falls = series[index].falls && last.map { last in last >= offset } != false
                series[index].currentRun = run
                series[index].observations.append(observation)
                readings[position, default: []].append(observation)
                extremes = extremes.map { held in (value < held.min.value ? observation : held.min, value > held.max.value ? observation : held.max) } ?? (observation, observation)
            case (let position?, .some, nil):
                let previous = series[index].observations.last?.run
                series[index].gaps[previous, default: []].append(position)
                missingSeries[position, default: []].append(index)
                series[index].currentRun = nil
            default: series[index].currentRun = nil
            }
        }
    }

    private mutating func arrange(after known: Int = 0) {
        let added = supplied[known...]
        switch added.first {
        case nil: return
        case .some where Self.isCategorical: positions.append(contentsOf: added)
        case .some where chain(positions.suffix(1), added).adjacentPairs().allSatisfy({ earlier, later in earlier < later }):
            positions.append(contentsOf: added)
            let step = positions[max(0, known - 1)...].adjacentPairs().lazy.compactMap(Self.distance(from:to:)).min()
            smallestStep = [smallestStep, step].compacted().min()
        case .some:
            positions = OrderedSet(supplied.sorted())
            smallestStep = positions.adjacentPairs().lazy.compactMap(Self.distance(from:to:)).min()
        }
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

    var statedColors: [Int: Color] { Dictionary(uniqueKeysWithValues: series.compactMap { series in series.style.color.map { color in (series.id, color) } }) }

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
        let domain = visible ?? offsetRange
        let marks = series.map { series in
            let candidates = visible.map { series.indices(in: $0, neighbors: neighbors) } ?? Array(series.observations.indices)
            let kept = series.thinned(candidates, over: domain, columns: max(1, columns), preservingRuns: false)
            let runs = kept.chunked { earlier, later in series.observations[earlier].run == series.observations[later].run }
            let (isolated, connected) = runs.partitioned { run in run.count > 1 }
            let lines = connected.joined().map { series.observations[$0] }
            let points = OrderedSet(chain(isolated.joined().lazy.map { series.observations[$0] }, notable.filter { $0.series == series.id }))
            let bridges = runs.adjacentPairs().flatMap { earlier, later -> [Observation] in
                switch (earlier.last, later.first) {
                case (let left?, let right?) where left + 1 == right:
                    var start = series.observations[left]
                    let end = series.observations[right]
                    start.run = end.run
                    return [start, end]
                default: return []
                }
            }
            return LineMarks(lines: lines, bridges: bridges, points: points.elements)
        }
        return LineMarks(lines: marks.flatMap(\.lines), bridges: marks.flatMap(\.bridges), points: marks.flatMap(\.points))
    }
}

// --- [BARS] ----------------------------------------------------------------------------

extension ChartData {
    func place(of position: Position.PrimitivePlottable, inBands isBanded: Bool) -> Double? { isBanded ? supplied.firstIndex(of: position).map(Double.init) : offset(of: position) }

    func bars(inBands isBanded: Bool, stacking: MarkStackingMethod?, filling share: Double) -> [Bar] {
        let slots = names.keys
        let width = (isBanded ? 1 : smallestStep ?? 1) * share
        let slot = stacking == nil ? width / Double(max(1, slots.count)) : width
        let part = stacking == nil && slots.count > 1 ? slot * share : slot
        let spans = Dictionary(readings.values.flatMap { held in zip(held, Self.stacked(held.map(\.value), by: stacking)) }) { _, latest in latest }
        return observations.compactMap { observation in
            let index = stacking == nil ? slots.firstIndex(of: observation.series) ?? 0 : 0
            return place(of: observation.position, inBands: isBanded).flatMap { place in
                let center = place - width / 2 + (Double(index) + 0.5) * slot
                let across = (center - part / 2)...(center + part / 2)
                return spans[observation].map { along in
                    Bar(observation: observation, across: across, along: along, slot: stacking == nil ? observation.series : 0, origin: isBanded ? 0 : origin)
                }
            }
        }
    }

    var barEnds: ClosedRange<Double>? {
        let reach = (smallestStep ?? 1) / 2
        return offsetRange.map { ends in (origin + ends.lowerBound - reach)...(origin + ends.upperBound + reach) }
    }

    private static func stacked(_ values: [Double], by method: MarkStackingMethod?) -> [ClosedRange<Double>] {
        switch method {
        case nil, .some(.unstacked): return values.map { value in min(0, value)...max(0, value) }
        case .some(let method):
            let total = values.reduce(0) { total, value in total + abs(value) }
            let scale = method == .normalized && total > 0 ? 1 / total : 1
            let shift = method == .center ? -total / 2 : 0
            let start: (below: Double, above: Double, last: ClosedRange<Double>) = (0, 0, 0...0)
            let ends = values.map { value in value * scale }.reductions(start) { held, value -> (below: Double, above: Double, last: ClosedRange<Double>) in
                let (below, above) = (held.below + min(value, 0), held.above + max(value, 0))
                return (below, above, value < 0 ? below...held.below : held.above...above)
            }
            return ends.dropFirst().map { end in (end.last.lowerBound + shift)...(end.last.upperBound + shift) }
        }
    }
}

extension ChartData.Series {
    func thinned(_ candidates: [Int], over domain: ClosedRange<Double>?, columns: Int, preservingRuns: Bool) -> [Int] {
        switch candidates.count {
        case let count where columns < (count + 3) / 4:
            let lower = domain?.lowerBound ?? 0
            let width = (domain?.upperBound ?? lower) - lower
            func column(_ index: Int) -> Int {
                let fraction = width > 0 && width.isFinite ? (observations[index].offset - lower) / width : 0
                return Int(min(Double(columns), max(-1, (fraction * Double(columns)).rounded(.down))))
            }
            func representatives(_ indices: ArraySlice<Int>) -> [Int] {
                let ends = indices.minAndMax { lhs, rhs in observations[lhs].value < observations[rhs].value }
                return Set([indices.first, ends?.min, ends?.max, indices.last].compacted()).sorted()
            }
            let ordered = rises || falls
            let buckets: [ArraySlice<Int>] =
                switch ordered {
                case true: candidates.chunked(on: column).map(\.1)
                case false: Dictionary(grouping: candidates, by: column).values.map { $0[...] }
                }
            let runs = buckets.flatMap { bucket in bucket.chunked(on: { observations[$0].run }).flatMap { _, run in representatives(run) } }
            let kept = preservingRuns || runs.count <= 4 * (columns + 1) ? runs : buckets.flatMap(representatives)
            return ordered ? kept : kept.sorted()
        default: return candidates
        }
    }

    fileprivate func indices(in visible: ClosedRange<Double>, neighbors: Int) -> [Int] {
        let offsets = observations.lazy.map(\.offset)
        func nearby(_ first: Int, _ last: Int) -> [Int] { Array((first - neighbors..<last + neighbors).clamped(to: observations.indices)) }
        return switch (rises, falls) {
        case (true, _): nearby(offsets.partitioningIndex { $0 >= visible.lowerBound }, offsets.partitioningIndex { $0 > visible.upperBound })
        case (_, true): nearby(offsets.partitioningIndex { $0 <= visible.upperBound }, offsets.partitioningIndex { $0 < visible.lowerBound })
        case (false, false):
            offsets.indices.filter { index in
                let window = (index - neighbors...index + neighbors).clamped(to: 0...(observations.count - 1))
                return offsets[window].minAndMax().map { low, high in low <= visible.upperBound && high >= visible.lowerBound } ?? false
            }
        }
    }
}
