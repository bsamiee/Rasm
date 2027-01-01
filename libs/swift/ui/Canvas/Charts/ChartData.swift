internal import Algorithms
public import Charts
internal import Encoding
internal import Foundation
internal import Interface
internal import MemberwiseInit
internal import OrderedCollections
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct ChartBand: Plottable, Hashable, Sendable {
    let index: Int

    init(_ index: Int) { self.index = index }

    init?(primitivePlottable: String) {
        switch Int(primitivePlottable) {
        case let index?: self.init(index)
        case nil: return nil
        }
    }

    var primitivePlottable: String { String(index) }
}

@MemberwiseInit(.public) public struct ChartSeries<Position: Plottable & Sendable>: Sendable {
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

        fileprivate var coordinates: (Position.PrimitivePlottable?, Double?) {
            func canonical<Number: BinaryFloatingPoint>(_ number: Number) -> Number { number.isZero ? .zero : number }
            let key = position.map { sample in
                let place = sample.primitivePlottable
                return (place as? any BinaryFloatingPoint).flatMap { canonical($0) as? Position.PrimitivePlottable } ?? place
            }
            return (key, value)
        }
    }

    @Init(label: "_") public let name: String
    public let samples: [Sample]
    @Init(default: nil) public let id: Int?
    @Init(.public) public private(set) var style: ChartSeriesStyle = .init()
}

extension ChartSeries.Sample: Equatable where Position: Equatable {}
extension ChartSeries: Equatable where Position: Equatable {}

public struct ChartData<Position: Plottable & Sendable>: ExpressibleByArrayLiteral, Sendable where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    struct Reading: Comparable, Hashable, Sendable {
        let series: Int
        let ordinal: Int

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.series, lhs.ordinal) < (rhs.series, rhs.ordinal) }
    }

    struct Occurrence: Equatable, Sendable {
        let position: Position.PrimitivePlottable?
        let value: Double?
        let run: Int
    }

    struct Observation: Hashable, Sendable {
        let source: Reading
        let position: Position.PrimitivePlottable
        let offset: Double
        let value: Double
        let series: Int
        let run: Int

        var ordinal: Int { source.ordinal }
    }

    struct Series: Equatable, Sendable {
        let id: Int
        let name: String
        let style: ChartSeriesStyle
        private(set) var occurrences: [Occurrence] = []
        private(set) var drawable: [Int] = []
        fileprivate var missing: [Int] = []
        fileprivate var rises = true
        fileprivate var falls = true

        fileprivate var isMonotone: Bool { rises || falls }

        fileprivate mutating func record<Samples: Sequence>(
            _ samples: Samples, at index: Int, supplied: inout OrderedSet<Position.PrimitivePlottable>, readings: inout [Position.PrimitivePlottable: [Reading]],
            bounds: inout (min: (value: Double, source: Reading), max: (value: Double, source: Reading))?, coordinates: (Samples.Element) -> (Position.PrimitivePlottable?, Double?)
        ) {
            let start = occurrences.count
            var prior = drawable.last.flatMap { occurrences[$0].position }
            var run = occurrences.last.flatMap { $0.value == nil ? nil : $0.run } ?? start
            var late: [Position.PrimitivePlottable: [Reading]] = [:]
            func register(_ key: Position.PrimitivePlottable, for source: Reading) -> Int {
                switch readings[key]?.last {
                case let last? where last.series > index: late[key, default: []].append(source)
                default: readings[key, default: []].append(source)
                }
                return supplied.append(key).index
            }
            let added = samples.enumerated().map { offset, sample -> Occurrence in
                let (key, value) = coordinates(sample)
                let source = Reading(series: index, ordinal: start + offset)
                let row = Occurrence(position: key, value: value, run: run)
                switch (key.map { ($0, register($0, for: source)) }, value) {
                case ((let key, let rank)?, let value?):
                    let previous = prior ?? key
                    let earlier = ChartData.isCategorical ? supplied.firstIndex(of: previous) : nil
                    rises = rises && (earlier.map { $0 <= rank } ?? (previous <= key))
                    falls = falls && (earlier.map { $0 >= rank } ?? (previous >= key))
                    prior = key
                    drawable.append(source.ordinal)
                    let next = (value: value, source: source)
                    let (low, high) = (bounds?.min ?? next, bounds?.max ?? next)
                    bounds = (min: next < low ? next : low, max: (-value, source) < (-high.value, high.source) ? next : high)
                case (.some, nil): missing.append(source.ordinal)
                case (nil, _): break
                }
                run = value == nil ? source.ordinal + 1 : run
                return row
            }
            occurrences.append(contentsOf: added)
            readings.merge(late) { existing, incoming in existing.merged(with: incoming, by: <) }
        }
    }

    struct LineMarks: Equatable, Sendable {
        let lines: [Observation]
        let bridges: [Observation]
        let isolated: [Observation]
        let highlights: [Observation]

        var points: [Observation] { isolated + highlights }

        func spacing(over visible: ClosedRange<Double>?, across width: CGFloat, projection: (@Sendable (Double) -> Double)? = nil) -> CGFloat? {
            (visible ?? lines.lazy.map(\.offset).extent).flatMap { range in
                let place = range.placement(using: projection)
                let shown = IteratorSequence(lines.makeIterator()).lazy.filter { range.contains($0.offset) }.map { (run: $0.run, x: place($0.offset)) }
                let steps = shown.adjacentPairs().lazy.compactMap { previous, next in previous.run == next.run ? abs(next.x - previous.x) : nil }
                return range.lowerBound < range.upperBound ? steps.min().map { CGFloat($0) * width } : nil
            }
        }
    }

    private(set) var series: [Series] = []
    private(set) var supplied: OrderedSet<Position.PrimitivePlottable> = []
    private var sorted: OrderedSet<Position.PrimitivePlottable> = []
    private(set) var readings: [Position.PrimitivePlottable: [Reading]] = [:]
    private(set) var smallestStep: Double?
    private var bounds: (min: (value: Double, source: Reading), max: (value: Double, source: Reading))?
    private var anchor: Position.PrimitivePlottable?
    private var isShifted = false

    public init(_ series: [ChartSeries<Position>] = []) {
        let reserved = Dictionary(series.enumerated().compactMap { index, item in item.id.map { id in (id, index) } }) { first, _ in first }
        let available = (0...).lazy.filter { id in reserved[id] == nil }
        self.series = zip(series.enumerated(), available).map { entry, fallback in
            let id = entry.element.id.flatMap { id in reserved[id] == entry.offset ? id : nil } ?? fallback
            var item = Series(id: id, name: entry.element.name, style: entry.element.style)
            item.record(entry.element.samples, at: entry.offset, supplied: &supplied, readings: &readings, bounds: &bounds, coordinates: \.coordinates)
            return item
        }
        arrange()
    }

    public init(arrayLiteral series: ChartSeries<Position>...) { self.init(series) }

    static var isCategorical: Bool { Position.PrimitivePlottable.self == String.self }
    static var isDated: Bool { Position.PrimitivePlottable.self == Date.self }
    static var isNumeric: Bool { !isCategorical && !isDated }

    var isOrdered: Bool { series.allSatisfy(\.isMonotone) }
    var positions: OrderedSet<Position.PrimitivePlottable> { Self.isCategorical ? supplied : sorted }
    var origin: Position.PrimitivePlottable? { isShifted ? anchor ?? sorted.first : nil }

    var extremes: (min: Observation, max: Observation)? {
        switch (bounds.flatMap { observation($0.min.source) }, bounds.flatMap { observation($0.max.source) }) {
        case (let low?, let high?): (low, high)
        default: nil
        }
    }

    var offsetRange: ClosedRange<Double>? {
        switch (positions.first.flatMap(offset(of:)), positions.last.flatMap(offset(of:))) {
        case (let first?, let last?) where first <= last: first...last
        default: nil
        }
    }

    // --- [UPDATES]

    @discardableResult public mutating func append(_ samples: some Sequence<ChartSeries<Position>.Sample>, to id: Int) -> Bool {
        series.firstIndex { $0.id == id }.map { index in
            series[index].record(samples, at: index, supplied: &supplied, readings: &readings, bounds: &bounds, coordinates: \.coordinates)
            arrange()
            return true
        } ?? false
    }

    private mutating func arrange() {
        let added = Self.isCategorical ? [] : supplied[sorted.count...].sorted()
        let start = added.first.map { first in sorted.partitioningIndex { $0 > first } } ?? sorted.count
        let later = Array(sorted[start...])
        sorted.removeLast(later.count)
        sorted.append(contentsOf: later.isEmpty ? added : later.merged(with: added, by: <))
        let end = added.last.flatMap(sorted.firstIndex(of:)).map { min($0 + 2, sorted.count) } ?? sorted.count
        let steps = sorted[max(0, start - 1)..<end].lazy.adjacentPairs().compactMap { former, next in Self.distance(from: former, to: next) }
        smallestStep = chain([smallestStep].compacted(), steps).min()
        func far(_ key: Position.PrimitivePlottable?) -> Bool { (key as? any BinaryInteger).map { Double($0).ulp > 1 } ?? false }
        isShifted = isShifted || far(sorted.first) || far(sorted.last)
    }

    // --- [PROJECTION]

    func plotted(on axes: ChartAxes) -> Self {
        let positionsFit = axes.isLinear || offsetRange.map { axes.position.admits($0.lowerBound) } != false
        let valuesFit = axes.isLinear || bounds.map { axes.value.admits($0.min.value) } != false
        func projected() -> Self {
            var result = Self([])
            result.supplied = supplied
            result.series = series.enumerated().map { index, item in
                var filtered = Series(id: item.id, name: item.name, style: item.style)
                filtered.record(item.occurrences, at: index, supplied: &result.supplied, readings: &result.readings, bounds: &result.bounds) { sample in
                    let fits = valuesFit || sample.value.map(axes.value.admits) != false
                    let placed = positionsFit || sample.position.flatMap(offset(of:)).map(axes.position.admits) == true
                    return fits && placed ? (sample.position, sample.value) : (nil, nil)
                }
                return filtered
            }
            result.supplied.formIntersection(result.readings.keys)
            result.arrange()
            result.isShifted = isShifted
            return result.relative(to: origin)
        }
        return positionsFit && valuesFit ? self : projected()
    }

    func isBanded(on axis: Axis) -> Bool { axis == .vertical || Self.isCategorical }

    func position(in band: ChartBand) -> Position.PrimitivePlottable? { supplied.indices.contains(band.index) ? supplied[band.index] : nil }

    consuming func relative(to key: Position.PrimitivePlottable?) -> Self {
        anchor = key
        return self
    }

    static func distance(from start: Position.PrimitivePlottable, to end: Position.PrimitivePlottable) -> Double? {
        switch (start, end) {
        case (let start as Date, let end as Date): return end.timeIntervalSince(start)
        case (let start as any BinaryFloatingPoint, let end as any BinaryFloatingPoint): return Double(end) - Double(start)
        case (let start as any BinaryInteger, let end as any BinaryInteger):
            return Int128(exactly: start).flatMap { first in
                Int128(exactly: end).map { last in
                    let (difference, overflow) = last.subtractingReportingOverflow(first)
                    return overflow ? Double(last) - Double(first) : Double(difference)
                }
            }
        default: return nil
        }
    }

    func offset(of position: Position.PrimitivePlottable) -> Double? {
        switch position {
        case let date as Date: date.timeIntervalSinceReferenceDate
        case let number as any BinaryFloatingPoint: Double(number)
        case _ where Self.isCategorical: supplied.firstIndex(of: position).map(Double.init)
        case let number as any BinaryInteger: origin.map { Self.distance(from: $0, to: position) } ?? Double(number)
        default: nil
        }
    }

    func offset(of position: Position.PrimitivePlottable, on axis: Axis) -> Double? { axis == .vertical ? supplied.firstIndex(of: position).map(Double.init) : offset(of: position) }

    func position(at place: Double) -> Position.PrimitivePlottable? {
        func integer<Number: BinaryInteger>(_: Number) -> Number? {
            let base = origin.flatMap { $0 as? Number }.flatMap { Int128(exactly: $0) } ?? 0
            return Int128(exactly: place.rounded()).flatMap { offset in
                let (sum, overflow) = base.addingReportingOverflow(offset)
                return overflow ? nil : Number(exactly: sum)
            }
        }
        func real<Number: BinaryFloatingPoint>(_: Number) -> Number? { Number(place).isFinite ? Number(place) : nil }
        return switch positions.first {
        case _ where !place.isFinite: nil
        case .some where Self.isCategorical: Int(exactly: place.rounded()).map { supplied[min(max(0, $0), supplied.count - 1)] }
        case is Date: Date(timeIntervalSinceReferenceDate: place) as? Position.PrimitivePlottable
        case let number as any BinaryInteger: integer(number) as? Position.PrimitivePlottable
        case let number as any BinaryFloatingPoint: real(number) as? Position.PrimitivePlottable
        default: nil
        }
    }

    func boundary(after position: Position.PrimitivePlottable, on axis: Axis = .horizontal) -> Double? {
        offset(of: position, on: axis).flatMap { start in
            switch (isBanded(on: axis), positions.firstIndex(of: position)) {
            case (true, _): start + 0.5
            case (false, let index?) where index + 1 < positions.count: offset(of: positions[index + 1]).map { next in (start...next).midpoint }
            case (false, _): nil
            }
        }
    }

    func place(of anchor: ChartGuide<Position>.Anchor, on axis: Axis) -> (place: Double, isLevel: Bool)? {
        let place: Double? =
            switch anchor {
            case .value(let value): value
            case .at(let key): offset(of: key.primitivePlottable, on: axis)
            case .after(let key): boundary(after: key.primitivePlottable, on: axis)
            }
        return place.flatMap { place in place.isFinite ? (place, anchor.isLevel) : nil }
    }

    func nearest(to place: Double, measuring distance: ((Position.PrimitivePlottable) -> Double?)? = nil) -> Position.PrimitivePlottable? {
        let index = positions.partitioningIndex { key in (offset(of: key) ?? -.infinity) >= place }
        let near = positions[max(0, index - 1)..<min(positions.count, index + 1)].lazy.compactMap { key -> (key: Position.PrimitivePlottable, away: Double)? in
            let away: Double? = distance == nil ? offset(of: key).map { start in abs(start - place) } : distance?(key)
            return away.flatMap { away in away.isNaN ? nil : (key, away) }
        }
        return near.min { one, other in one.away < other.away }?.key
    }

    func scrollWidth(spacing: CGFloat, limit: CGFloat) -> CGFloat? {
        let steps: Double
        switch (Self.isCategorical, offsetRange, smallestStep) {
        case (true, _, _): steps = positions.count > 1 ? Double(positions.count) : 0
        case (false, let range?, let step?) where step.isFinite:
            let span = range.upperBound - range.lowerBound
            steps = span.isFinite ? span / step : range.halfSpan / step * 2
        case (false, .some, .some): steps = 1
        default: steps = 0
        }
        let width = CGFloat(steps) * spacing
        return width > 0 && spacing.isFinite && limit > 0 && limit.isFinite ? min(limit, width) : nil
    }
}

extension ChartData: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.origin == rhs.origin && lhs.series == rhs.series && lhs.supplied == rhs.supplied } }

extension ChartData {

    // --- [SERIES]

    var names: OrderedDictionary<Int, String> { OrderedDictionary(uniqueKeysWithValues: series.lazy.filter { !$0.drawable.isEmpty }.map { ($0.id, $0.name) }) }
    var statedColors: [Int: Color] { Dictionary(uniqueKeysWithValues: series.compactMap { series in series.style.color.map { color in (series.id, color) } }) }

    func symbols(differentiatesWithoutColor: Bool) -> [Int: ChartSeriesStyle.Symbol] {
        Dictionary(
            uniqueKeysWithValues: zip(series, ChartSeriesStyle.Symbol.allCases.cycled()).compactMap { series, cue in
                (series.style.symbol ?? (differentiatesWithoutColor ? cue : nil)).map { symbol in (series.id, symbol) }
            })
    }

    func table(positions: String, series: String, values: String, includingGaps: Bool = false, locale: Locale = .current) -> [[String]] {
        let elapsed = Self.isDated ? [String(localized: "Seconds since 2001-01-01 00:00 UTC", bundle: .module, locale: locale)] : []
        let rows = self.series.flatMap { item in
            item.occurrences.lazy.filter { includingGaps || $0.value != nil }.compactMap { occurrence in
                occurrence.position.map { position in
                    let date = position as? Date
                    let stated = date?.formatted(.fractionalISO8601) ?? String(describing: position)
                    return [stated, item.name, occurrence.value.map { String($0) } ?? ""] + [date.map { String($0.timeIntervalSinceReferenceDate) }].compacted()
                }
            }
        }
        return [[positions, series, values] + elapsed] + rows
    }

    func observation(_ source: Reading, at place: Double? = nil, run: Int? = nil) -> Observation? {
        let item = series[source.series]
        let row = item.occurrences[source.ordinal]
        return row.position.flatMap { position in
            row.value.flatMap { value in (place ?? offset(of: position)).map { Observation(source: source, position: position, offset: $0, value: value, series: item.id, run: run ?? row.run) } }
        }
    }

    func samples(in visible: ClosedRange<Double>?) -> [Observation] {
        series.indices.flatMap { index in ordinals(of: index, in: visible, neighbors: 0).compactMap { observation(Reading(series: index, ordinal: $0)) } }
    }

    func lineMarks(in visible: ClosedRange<Double>?, columns: Int, neighbors: Int = 1, marksExtremes: Bool = false, projection: (@Sendable (Double) -> Double)? = nil) -> LineMarks {
        let range = visible ?? offsetRange
        let runs = series.indices.flatMap { index -> [(series: Int, ordinals: ArraySlice<Int>)] in
            let item = series[index]
            let shown = ordinals(of: index, in: visible, neighbors: neighbors)
            let kept = thinned(shown, in: item, over: range, columns: columns, projection: projection)
            func reaches(_ first: Int, _ last: Int) -> Bool {
                let start = item.occurrences[first]
                let end = item.occurrences[last]
                let rises = (start.position.flatMap(offset(of:)) ?? 0) <= (end.position.flatMap(offset(of:)) ?? 0)
                let offsets = item.occurrences[first...last].lazy.compactMap { $0.position.flatMap(offset(of:)) }
                return offsets.adjacentPairs().allSatisfy { former, next in
                    let (low, high) = rises ? (former, next) : (next, former)
                    return low <= high && visible?.overlaps(low...high) != false
                }
            }
            return kept.chunked { first, last in item.occurrences[first].run == item.occurrences[last].run && (item.isMonotone || visible == nil && last == first + 1 || reaches(first, last)) }.map {
                ordinals in (index, ordinals)
            }
        }
        func row(_ index: Int, _ ordinal: Int, in group: Int) -> Observation? { observation(Reading(series: index, ordinal: ordinal), run: group) }
        let lines = runs.enumerated().flatMap { group, run -> [Observation] in run.ordinals.count > 1 ? run.ordinals.compactMap { row(run.series, $0, in: group) } : [] }
        let isolated = runs.enumerated().compactMap { group, run in run.ordinals.count == 1 ? run.ordinals.first.flatMap { row(run.series, $0, in: group) } : nil }
        let bridges = runs.adjacentPairs().enumerated().flatMap { group, pair -> [Observation] in
            let (left, right) = pair
            switch (left.ordinals.last, right.ordinals.first) {
            case (let first?, let last?) where left.series == right.series && last > first + 1:
                let gap = series[left.series].occurrences[(first + 1)..<last]
                return gap.allSatisfy { $0.position != nil && $0.value == nil } ? [first, last].compactMap { row(left.series, $0, in: ~group) } : []
            default: return []
            }
        }
        let notable = marksExtremes ? bounds.map { [$0.min.source, $0.max.source] } ?? [] : []
        let highlights = notable.uniqued().compactMap { source in lines.first { $0.source == source && visible?.contains($0.offset) != false } }
        return LineMarks(lines: lines, bridges: bridges, isolated: isolated, highlights: highlights)
    }

    func overview(
        of index: Int, columns: Int, projection: (@Sendable (Double) -> Double)? = nil, in visible: ClosedRange<Double>? = nil, values: ClosedRange<Double>? = nil
    ) -> (ordinals: [Int], missing: Int) {
        let item = series[index]
        let shown = ordinals(of: index, in: visible, neighbors: 0)
        let admitted = values.map { range in shown.filter { item.occurrences[$0].value.map(range.contains) == true }[...] } ?? shown
        let drawn = thinned(admitted, in: item, over: visible ?? offsetRange, columns: columns, projection: projection)
        let blanks = visible.map { range in item.missing.filter { ordinal in item.occurrences[ordinal].position.flatMap(offset(of:)).map(range.contains) == true } } ?? item.missing
        let available = 4 * (max(1, min(columns, item.drawable.count + item.missing.count)) + 1) - drawn.count
        switch available {
        case 1... where !blanks.isEmpty:
            let breaks: [Int] =
                blanks.count <= available
                ? []
                : drawn.adjacentPairs().compactMap { first, next -> Int? in
                    let index = blanks.partitioningIndex { $0 > first }
                    return index < blanks.count && blanks[index] < next ? blanks[index] : nil
                }
            let gaps = breaks.isEmpty ? blanks : breaks
            let stride = 1 + max(0, gaps.count - 1) / available
            return (Array(drawn).merged(with: Array(gaps.striding(by: stride)), by: <), blanks.count)
        default: return (Array(drawn), blanks.count)
        }
    }

    private func ordinals(of index: Int, in visible: ClosedRange<Double>?, neighbors: Int) -> ArraySlice<Int> {
        let item = series[index]
        let drawable = item.drawable.indices
        func place(_ index: Int) -> Double { item.occurrences[item.drawable[index]].position.flatMap(offset(of:)) ?? .nan }
        func nearby(_ range: Range<Int>) -> Range<Int> {
            let count = max(0, neighbors)
            return (range.lowerBound - min(range.lowerBound, count))..<(range.upperBound + min(drawable.count - range.upperBound, count))
        }
        switch visible {
        case nil: return item.drawable[...]
        case let visible? where item.isMonotone:
            let first = drawable.partitioningIndex { item.rises ? place($0) >= visible.lowerBound : place($0) <= visible.upperBound }
            let end = drawable[first...].partitioningIndex { item.rises ? place($0) > visible.upperBound : place($0) < visible.lowerBound }
            return item.drawable[nearby(first..<end)]
        case let visible? where neighbors <= 0: return drawable.compactMap { visible.contains(place($0)) ? item.drawable[$0] : nil }[...]
        case let visible?:
            let places = drawable.map(place)
            let shown = drawable.lazy.filter { index in
                let run = item.occurrences[item.drawable[index]].run
                let above = places[index] > visible.upperBound
                return visible.contains(places[index])
                    || nearby(index..<(index + 1)).contains { slot in
                        item.occurrences[item.drawable[slot]].run == run && (above ? places[slot] <= visible.upperBound : places[slot] >= visible.lowerBound)
                    }
            }
            return Array(shown.map { item.drawable[$0] })[...]
        }
    }

    private func thinned(_ ordinals: ArraySlice<Int>, in item: Series, over range: ClosedRange<Double>?, columns: Int, projection: (@Sendable (Double) -> Double)?) -> ArraySlice<Int> {
        let count = min(max(1, columns), ordinals.count)
        let limit = 4 * (count + 1)
        func value(_ index: Int) -> Double { item.occurrences[index].value ?? 0 }
        func kept(_ visit: (first: Int, low: Int, high: Int, last: Int)) -> [Int] {
            let (first, low, high, last) = visit
            let candidates: [4 of Int] = [first, min(low, high), max(low, high), last]
            return candidates.indices.compactMap { index in index == 0 || candidates[index - 1] != candidates[index] ? candidates[index] : nil }
        }
        switch range {
        case let range? where ordinals.count > limit:
            let place = range.placement(using: projection)
            func column(_ ordinal: Int) -> Int {
                let offset = item.occurrences[ordinal].position.flatMap(self.offset(of:)) ?? range.lowerBound
                return Int(place(offset) * Double(count))
            }
            let visits = sequence(state: ordinals) { remaining -> (Int, (first: Int, low: Int, high: Int, last: Int))? in
                let start = remaining.startIndex
                return remaining.first.map { first in
                    let slot = column(first)
                    let tail = remaining.indices.dropFirst().prefix { index in remaining[index] - first == index - start && column(remaining[index]) == slot }
                    let extrema = tail.reduce((low: first, high: first)) { held, index in
                        let next = remaining[index]
                        return (low: value(next) < value(held.low) ? next : held.low, high: value(next) > value(held.high) ? next : held.high)
                    }
                    let last = first + tail.count
                    remaining.removeFirst(tail.count + 1)
                    return (slot, (first, extrema.low, extrema.high, last))
                }
            }
            let stream = AnyIterator(visits)
            let head = Array(stream.prefix(limit + 1))
            let separate = head.flatMap { kept($0.1) }
            func pooled() -> ArraySlice<Int> {
                let slots = [Int: (first: Int, low: Int, high: Int, last: Int)](chain(head, stream)) { a, b in
                    (a.first, value(b.low) < value(a.low) ? b.low : a.low, value(b.high) > value(a.high) ? b.high : a.high, b.last)
                }
                return slots.values.flatMap(kept).sorted()[...]
            }
            return separate.count <= limit ? separate[...] : pooled()
        default: return ordinals
        }
    }

    // --- [BARS]

    var barEnds: ClosedRange<Double>? {
        let reach = halfStep
        return offsetRange.map { ends in (ends.lowerBound - reach...ends.upperBound + reach).clamped(to: .finite) }
    }

    private var halfStep: Double {
        switch smallestStep {
        case let step? where step.isFinite: return step / 2
        case .some: return offsetRange?.halfSpan ?? 0
        case nil:
            let unit: Double = offsetRange?.lowerBound.ulp ?? 0
            return max(0.5, unit * 2)
        }
    }

    func bars(inBands isBanded: Bool, stacking: MarkStackingMethod?, filling share: Double, positionFloor: Double? = nil, valueFloor: Double? = nil) -> [SeriesMarks<Position>.Mark] {
        let slots = stacking == nil ? OrderedSet(series.indices.filter { !series[$0].drawable.isEmpty }) : []
        let count = Double(max(1, slots.count))
        let fraction = share.isFinite ? min(1, max(0, share)) : 0
        let inset = count > 1 ? (1 - fraction) / 2 : 0
        let half = (isBanded ? 0.5 : halfStep) * fraction
        let levels = valueFloor.map { $0...Double.greatestFiniteMagnitude } ?? .finite
        return (isBanded ? supplied : positions).flatMap { position -> [SeriesMarks<Position>.Mark] in
            let place = isBanded ? supplied.firstIndex(of: position).map(Double.init) ?? 0 : offset(of: position) ?? 0
            let log = isBanded ? nil : positionFloor.flatMap { floor in NumericScale(in: (place - half...place + half).clamped(to: floor...Double.greatestFiniteMagnitude), position: .logarithmic) }
            func edge(_ boundary: Double) -> Double {
                let share = boundary / count
                return log?.value(at: share) ?? place.addingProduct(half, 2 * share - 1)
            }
            let entries = readings[position, default: []].lazy.compactMap { observation($0, at: place) }
            let stacked = stacking != nil && stacking != .unstacked
            let measures = entries.lazy.map(\.value)
            let center = stacking == .center ? measures.reduce(0.0) { total, value in total + value / 2 } : 0
            let magnitude = stacking == .normalized ? measures.lazy.map(\.magnitude).max() ?? 0 : 0
            let total = magnitude > 0 ? measures.reduce(0.0) { sum, value in sum + abs(value) / magnitude } : 1
            let base = (above: -center, below: -center, mark: SeriesMarks<Position>.Mark?.none)
            let segments = entries.reductions(base) { held, row -> (above: Double, below: Double, mark: SeriesMarks<Position>.Mark?) in
                let slot = Double(slots.firstIndex(of: row.source.series) ?? 0)
                let across = (edge(slot + inset)...edge(slot + 1 - inset)).clamped(to: .finite)
                let start = stacked ? (row.value < 0 ? held.below : held.above) : 0
                let end = start + (magnitude > 0 ? row.value / magnitude / total : row.value)
                let along = (min(start, end)...max(start, end)).clamped(to: levels)
                let mark = end.isFinite ? SeriesMarks.Mark(observation: row, name: series[row.source.series].name, across: across, along: along) : nil
                let next = end.isFinite ? end : start
                return row.value < 0 ? (held.above, next, mark) : (next, held.below, mark)
            }
            return segments.compactMap(\.mark)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence where Element: Comparable { var extent: ClosedRange<Element>? { minAndMax().map { ends in ends.min...ends.max } } }

extension ClosedRange<Double> {
    static var finite: Self { -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude }

    var halfSpan: Double {
        let span = upperBound - lowerBound
        return span.isFinite ? span / 2 : upperBound / 2 - lowerBound / 2
    }

    var midpoint: Double {
        let sum = lowerBound + upperBound
        return sum.isFinite ? sum / 2 : lowerBound / 2 + upperBound / 2
    }

    var logarithmicMidpoint: Double { lowerBound == upperBound ? lowerBound : NumericScale(in: self, position: .logarithmic)?.value(at: 0.5) ?? midpoint }

    fileprivate func placement(using projection: (@Sendable (Double) -> Double)?) -> (Double) -> Double {
        projection.flatMap { project -> ((Double) -> Double)? in
            let (low, high) = (project(lowerBound), project(upperBound))
            let scale = low.isFinite && high.isFinite && low < high ? NumericScale(in: low...high) : nil
            return scale.map { scale in { value in scale.fraction(of: project(value)) } }
        } ?? NumericScale(in: self).fraction(of:)
    }

    var widened: Self {
        let held = clamped(to: .finite)
        let step = Swift.max(1, held.lowerBound.ulp)
        return held.lowerBound < held.upperBound ? held : (held.lowerBound - step...held.upperBound + step).clamped(to: .finite)
    }
}
