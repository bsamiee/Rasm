internal import Algorithms
public import Charts
internal import Encoding
internal import Foundation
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
        var run: Int

        var ordinal: Int { source.ordinal }

        func drawn(in group: Int) -> Self {
            var row = self
            row.run = group
            return row
        }
    }

    struct Series: Equatable, Sendable {
        let id: Int
        let name: String
        let style: ChartSeriesStyle
        fileprivate(set) var occurrences: [Occurrence] = []
        fileprivate(set) var drawable: [Int] = []
        fileprivate(set) var positioned = 0
        fileprivate var rises = true
        fileprivate var falls = true

        fileprivate var isMonotone: Bool { rises || falls }

        fileprivate func bridge(from earlier: [Observation], to later: [Observation]) -> [Observation]? {
            switch (earlier.last, later.first) {
            case (let start?, let end?) where start.run != end.run && drawable[drawable.partitioningIndex { $0 > start.ordinal }...].first == end.ordinal: [start, end]
            default: nil
            }
        }

        fileprivate mutating func record(_ samples: some Sequence<ChartSeries<Position>.Sample>) -> Range<Int> {
            let first = occurrences.count
            func key(_ position: Position.PrimitivePlottable) -> Position.PrimitivePlottable {
                switch position {
                case let number as Double where number.isZero: (Double.zero as? Position.PrimitivePlottable) ?? position
                case let number as Float where number.isZero: (Float.zero as? Position.PrimitivePlottable) ?? position
                default: position
                }
            }
            let recorded = samples.enumerated().lazy.reductions(occurrences.last) { prior, entry -> Occurrence? in
                Occurrence(
                    position: entry.element.position.map { key($0.primitivePlottable) }, value: entry.element.value, run: prior.flatMap { $0.value == nil ? nil : $0.run } ?? first + entry.offset)
            }
            occurrences.append(contentsOf: recorded.dropFirst().compacted())
            let added = first..<occurrences.count
            drawable.append(contentsOf: added.filter { occurrences[$0].value != nil })
            return added
        }
    }

    struct LineMarks: Equatable, Sendable {
        let lines: [Observation]
        let bridges: [Observation]
        let points: [Observation]

        func spacing(over visible: ClosedRange<Double>?, across width: CGFloat) -> CGFloat? {
            let half: Double = (visible ?? lines.lazy.map(\.offset).extent)?.halfSpan ?? 0
            let steps = lines.adjacentPairs().lazy.filter { former, next in former.run == next.run }.map { former, next -> Double in abs(next.offset / 2 - former.offset / 2) }
            return half > 0 ? steps.min().map { step in CGFloat(step / half) * width } : nil
        }
    }

    private final class Revision: Sendable {}

    private(set) var series: [Series] = []
    private(set) var supplied: OrderedSet<Position.PrimitivePlottable> = []
    private(set) var positions: OrderedSet<Position.PrimitivePlottable> = []
    private(set) var readings: [Position.PrimitivePlottable: [Reading]] = [:]
    private(set) var smallestStep: Double?
    private var bounds: (min: Reading, max: Reading)?
    private var anchor: Position.PrimitivePlottable?
    private var revision = Revision()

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
    static var isNumeric: Bool { !isCategorical && !isDated }

    var isOrdered: Bool { series.allSatisfy(\.isMonotone) }

    var origin: Position.PrimitivePlottable? {
        func far(_ key: Position.PrimitivePlottable?) -> Bool { (key as? any BinaryInteger).map { abs(Double($0)) >= Double(1 << (Double.significandBitCount + 1)) } ?? false }
        return far(positions.first) || far(positions.last) ? anchor ?? positions.first : nil
    }

    var extremes: (min: Observation, max: Observation)? {
        switch (bounds.flatMap { observation($0.min) }, bounds.flatMap { observation($0.max) }) {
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
        switch series.firstIndex(where: { $0.id == id }) {
        case let index?:
            let (known, count) = (supplied.count, series[index].occurrences.count)
            record(samples, at: index)
            arrange(after: known)
            revision = series[index].occurrences.count == count ? revision : Revision()
            return true
        case nil: return false
        }
    }

    private mutating func record(_ samples: some Sequence<ChartSeries<Position>.Sample>, at index: Int) {
        let former = series[index].drawable.count
        let added = series[index].record(samples)
        let item = series[index]
        let keyed = added.compactMap { ordinal in item.occurrences[ordinal].position.map { (position: $0, source: Reading(series: index, ordinal: ordinal)) } }
        series[index].positioned += keyed.count
        supplied.append(contentsOf: keyed.lazy.map(\.position))
        Dictionary(grouping: keyed, by: \.position).forEach { position, entries in
            let place = readings[position].map { bucket in (bucket.last?.series ?? index) <= index ? bucket.endIndex : bucket.partitioningIndex { $0.series > index } } ?? 0
            readings[position, default: []].insert(contentsOf: entries.lazy.map(\.source), at: place)
        }
        let steps = item.drawable[max(0, former - 1)...].compactMap { item.occurrences[$0].position }.adjacentPairs()
        series[index].rises = item.rises && steps.allSatisfy { former, next in ascends(from: former, to: next) }
        series[index].falls = item.falls && steps.allSatisfy { former, next in ascends(from: next, to: former) }
        let sources = chain([bounds?.min, bounds?.max].compacted(), item.drawable[former...].lazy.map { Reading(series: index, ordinal: $0) })
        func value(_ source: Reading) -> Double { series[source.series].occurrences[source.ordinal].value ?? 0 }
        let low = sources.min { one, other in (value(one), one) < (value(other), other) }
        let high = sources.min { one, other in (-value(one), one) < (-value(other), other) }
        bounds = low.flatMap { low in high.map { (min: low, max: $0) } }
    }

    private func ascends(from first: Position.PrimitivePlottable, to second: Position.PrimitivePlottable) -> Bool {
        Self.isCategorical ? (supplied.firstIndex(of: first) ?? 0) <= (supplied.firstIndex(of: second) ?? 0) : first <= second
    }

    private mutating func arrange(after known: Int = 0) {
        let added = supplied[known...]
        let ordered = Self.isCategorical ? Array(added) : added.sorted()
        let start = Self.isCategorical ? positions.count : ordered.first.map { first in positions.partitioningIndex { $0 > first } } ?? positions.count
        let later = Array(positions[start...])
        positions.removeLast(later.count)
        positions.append(contentsOf: later.isEmpty ? ordered : later.merged(with: ordered, by: <))
        let step = positions[max(0, start - 1)...].lazy.adjacentPairs().compactMap { former, next in Self.distance(from: former, to: next) }.min()
        smallestStep = [smallestStep, step].compacted().min()
    }

    // --- [PROJECTION]

    func isBanded(on axis: Axis) -> Bool { axis == .vertical || Self.isCategorical }

    func position(in band: ChartBand) -> Position.PrimitivePlottable? { supplied.indices.contains(band.index) ? supplied[band.index] : nil }

    func relative(to key: Position.PrimitivePlottable?) -> Self {
        var data = self
        data.anchor = key
        return data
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
        let near = positions[max(0, index - 1)..<min(positions.count, index + 1)].compactMap { key -> (key: Position.PrimitivePlottable, away: Double)? in
            let away: Double? = distance == nil ? offset(of: key).map { start in abs(start - place) } : distance?(key)
            return away.map { away in (key, away) }
        }
        return near.min { one, other in one.away < other.away }?.key
    }

    func scrollWidth(spacing: CGFloat, limit: CGFloat) -> CGFloat? {
        let steps =
            switch (Self.isCategorical, offsetRange, smallestStep) {
            case (true, _, _): positions.count > 1 ? Double(positions.count) : 0
            case (false, let range?, let step?): step.isFinite ? (range.upperBound - range.lowerBound) / step : 1
            default: 0.0
            }
        let width = CGFloat(steps) * spacing
        return width > 0 && spacing.isFinite && limit > 0 && limit.isFinite ? min(limit, width) : nil
    }
}

extension ChartData: Equatable { public static func == (lhs: Self, rhs: Self) -> Bool { lhs.revision === rhs.revision || lhs.series == rhs.series && lhs.supplied == rhs.supplied } }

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
            item.occurrences.filter { includingGaps || $0.value != nil }.compactMap { occurrence in
                occurrence.position.map { position in
                    let date = position as? Date
                    let stated = date?.formatted(.fractionalISO8601) ?? String(describing: position)
                    return [stated, item.name, occurrence.value.map { String($0) } ?? ""] + [date.map { String($0.timeIntervalSinceReferenceDate) }].compacted()
                }
            }
        }
        return [[positions, series, values] + elapsed] + rows
    }

    func observation(_ source: Reading, inBands: Bool = false) -> Observation? {
        let item = series[source.series]
        let occurrence = item.occurrences[source.ordinal]
        switch (occurrence.position, occurrence.value) {
        case (let position?, let value?):
            let place = inBands ? supplied.firstIndex(of: position).map(Double.init) : offset(of: position)
            return place.map { Observation(source: source, position: position, offset: $0, value: value, series: item.id, run: occurrence.run) }
        default: return nil
        }
    }

    func samples(in visible: ClosedRange<Double>?) -> [Observation] { series.indices.flatMap { rows(of: $0, in: visible, neighbors: 0) } }
    func mark(_ row: Observation, isDecoration: Bool) -> SeriesMarks<Position>.Mark {
        SeriesMarks.Mark(observation: row, name: series[row.source.series].name, across: row.offset...row.offset, along: row.value...row.value, isDecoration: isDecoration)
    }

    func lineMarks(in visible: ClosedRange<Double>?, columns: Int, neighbors: Int = 1, marksExtremes: Bool = false) -> LineMarks {
        let parts = series.indices.map { index in segments(of: index, in: visible, columns: columns, neighbors: neighbors) }
        let runs = parts.joined().enumerated()
        let gaps: [[Observation]] = zip(series, parts).flatMap { item, parts in parts.adjacentPairs().compactMap { earlier, later in item.bridge(from: earlier, to: later) } }
        let lines: [Observation] = runs.flatMap { group, run in run.count > 1 ? run.map { row in row.drawn(in: group) } : [] }
        let count = parts.lazy.map(\.count).reduce(0, +)
        let bridges: [Observation] = gaps.enumerated().flatMap { index, ends in ends.map { row in row.drawn(in: count + index) } }
        let notable: [Observation] = (marksExtremes ? [extremes?.min, extremes?.max] : []).compactMap(\.self).filter { row in visible?.contains(row.offset) != false }
        let isolated: [Observation] = runs.compactMap { group, run in run.count == 1 ? run.first?.drawn(in: group) : nil }
        return LineMarks(lines: lines, bridges: bridges, points: (isolated + notable).uniqued(on: \.source))
    }

    func overview(of index: Int, columns: Int) -> [Int] {
        let item = series[index]
        let rows = rows(of: index, in: nil, neighbors: 0)
        let drawn = Self.thinned(rows, over: offsetRange, columns: columns, ordered: item.isMonotone).map { rows[$0].ordinal }
        let blanks = item.occurrences.indices.filter { item.occurrences[$0].position != nil && item.occurrences[$0].value == nil }
        let breaks = drawn.adjacentPairs().lazy.compactMap { first, next -> Int? in
            let index = blanks.partitioningIndex { $0 > first }
            return index < blanks.count && blanks[index] < next ? blanks[index] : nil
        }
        let budget = 4 * (max(1, min(columns, item.occurrences.count)) + 1)
        let gaps = blanks.count + drawn.count <= budget ? blanks : Array(breaks)
        let available = max(0, budget - drawn.count)
        let stride = 1 + max(0, gaps.count - 1) / max(1, available)
        return drawn.merged(with: Array(gaps.striding(by: stride).prefix(available)), by: <)
    }

    private func segments(of index: Int, in visible: ClosedRange<Double>?, columns: Int, neighbors: Int) -> [[Observation]] {
        let (held, ordered) = (rows(of: index, in: visible, neighbors: neighbors), series[index].isMonotone)
        let kept = Self.thinned(held, over: visible ?? offsetRange, columns: columns, ordered: ordered)
        let parts = kept.chunked { first, second in
            let (start, end) = (held[first], held[second])
            let follows = start.run == end.run && end.ordinal - start.ordinal == second - first
            return follows
                && (ordered
                    || held[first...second].adjacentPairs().allSatisfy { left, right in
                        let (low, high) = start.offset <= end.offset ? (left.offset, right.offset) : (right.offset, left.offset)
                        return low <= high && visible?.overlaps(low...high) != false
                    })
        }
        return parts.map { part in part.map { index in held[index] } }
    }

    private static func thinned(_ rows: [Observation], over domain: ClosedRange<Double>?, columns: Int, ordered: Bool) -> [Int] {
        let count = min(max(1, columns), max(1, rows.count))
        let limit = 4 * (count + 1)
        switch domain {
        case let domain? where rows.count > limit:
            func column(_ index: Int) -> Int {
                let share: Double = domain.halfSpan > 0 ? (rows[index].offset / 2 - domain.lowerBound / 2) / domain.halfSpan : 0
                return Int((max(0, min(1, share)) * Double(count)).rounded(.down))
            }
            func representatives(_ bucket: some BidirectionalCollection<Int>) -> [Int] {
                let low = bucket.min { one, other in rows[one].value < rows[other].value }
                let high = bucket.max { one, other in rows[one].value < rows[other].value }
                return [bucket.first, low, high, bucket.last].compacted().uniqued().sorted()
            }
            let visits = rows.indices.lazy.chunked { a, b in rows[a].ordinal + 1 == rows[b].ordinal && column(a) == column(b) }
            let separate = Array(visits.flatMap { representatives($0) }.prefix(limit + 1))
            return switch (separate.count <= limit, ordered) {
            case (true, _): separate
            case (false, true): rows.indices.chunked(on: column).flatMap { representatives($0.1) }
            case (false, false): Dictionary(grouping: rows.indices, by: column).values.flatMap { representatives($0) }.sorted()
            }
        default: return Array(rows.indices)
        }
    }

    private func rows(of index: Int, in visible: ClosedRange<Double>?, neighbors: Int) -> [Observation] {
        let item = series[index]
        let drawable = item.drawable.indices
        func place(_ index: Int) -> Double { item.occurrences[item.drawable[index]].position.flatMap(offset(of:)) ?? .nan }
        func nearby(_ range: Range<Int>) -> Range<Int> { max(0, range.lowerBound - neighbors)..<min(drawable.count, range.upperBound + neighbors) }
        func ordered(in visible: ClosedRange<Double>) -> [Int] {
            let first = drawable.partitioningIndex { item.rises ? place($0) >= visible.lowerBound : place($0) <= visible.upperBound }
            let end = drawable.partitioningIndex { item.rises ? place($0) > visible.upperBound : place($0) < visible.lowerBound }
            return Array(nearby(first..<max(first, end)))
        }
        func shown(in visible: ClosedRange<Double>) -> [Int] {
            func crosses(_ index: Int) -> Bool {
                let run = item.occurrences[item.drawable[index]].run
                return nearby(index..<index + 1).lazy.filter { item.occurrences[item.drawable[$0]].run == run }.map(place).extent?.overlaps(visible) == true
            }
            return item.isMonotone ? ordered(in: visible) : drawable.filter(crosses)
        }
        func row(_ slot: Int) -> Observation? { observation(Reading(series: index, ordinal: item.drawable[slot])) }
        return visible.map { shown(in: $0).compactMap(row) } ?? drawable.compactMap(row)
    }

    // --- [BARS]

    var barEnds: ClosedRange<Double>? {
        let reach = halfStep
        return offsetRange.map { ends in (ends.lowerBound - reach...ends.upperBound + reach).clamped(to: .finite) }
    }

    private var halfStep: Double {
        let step = smallestStep ?? max(1, (offsetRange?.lowerBound.ulp ?? 0) * 4)
        return step.isFinite ? step / 2 : offsetRange?.halfSpan ?? 0
    }

    func bars(inBands isBanded: Bool, stacking: MarkStackingMethod?, filling share: Double) -> [SeriesMarks<Position>.Mark] {
        let slots = names.keys
        let fraction = share.isFinite ? min(1, max(0, share)) : 0
        let half = (isBanded ? 0.5 : halfStep) * fraction
        let count = stacking == nil ? max(1, slots.count) : 1
        let width = half / Double(count)
        let radius = count > 1 ? width * fraction : width
        return (isBanded ? supplied : positions).flatMap { position in
            let rows = readings[position, default: []].compactMap { observation($0, inBands: isBanded) }
            let levels = rows.lazy.reductions((above: 0.0, below: 0.0)) { held, row -> (above: Double, below: Double) in
                let tip = (row.value < 0 ? held.below : held.above) + row.value
                return tip.isFinite ? (row.value < 0 ? (above: held.above, below: tip) : (above: tip, below: held.below)) : held
            }
            return zip(rows, levels).compactMap { row, held -> SeriesMarks<Position>.Mark? in
                let index = count > 1 ? slots.firstIndex(of: row.series) ?? 0 : 0
                let shift = Double(2 * index + 1 - count) * width
                let across = (row.offset + (shift - radius)...row.offset + (shift + radius)).clamped(to: .finite)
                let base = stacking == .standard ? (row.value < 0 ? held.below : held.above) : 0
                let tip = base + row.value
                return tip.isFinite ? SeriesMarks.Mark(observation: row, name: series[row.source.series].name, across: across, along: min(base, tip)...max(base, tip)) : nil
            }
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Sequence where Element: Comparable { var extent: ClosedRange<Element>? { minAndMax().map { ends in ends.min...ends.max } } }

extension ClosedRange<Double> {
    static var finite: Self { -Double.greatestFiniteMagnitude...Double.greatestFiniteMagnitude }

    var halfSpan: Double { upperBound / 2 - lowerBound / 2 }

    var midpoint: Double {
        let span = upperBound - lowerBound
        return span.isFinite ? lowerBound + span / 2 : lowerBound / 2 + upperBound / 2
    }

    var widened: Self {
        let held = clamped(to: .finite)
        let step = Swift.max(1, held.lowerBound.ulp)
        return held.lowerBound < held.upperBound ? held : (held.lowerBound - step...held.upperBound + step).clamped(to: .finite)
    }
}
