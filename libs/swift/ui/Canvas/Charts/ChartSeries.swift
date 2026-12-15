internal import Algorithms
public import Charts
public import Foundation
internal import Interface
internal import Observation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public struct ChartSeries<Position: Plottable & Sendable>: Sendable {
    public struct Sample: Sendable {
        public let position: Position?
        public let value: Double?

        public init(_ position: Position, _ value: Double?) {
            let primitive = position.primitivePlottable
            let isFinite =
                switch primitive {
                case let number as any FloatingPoint: number.isFinite
                case let date as Date: date.timeIntervalSinceReferenceDate.isFinite
                default: true
                }
            self.position = isFinite ? position : nil
            self.value = isFinite && value?.isFinite == true ? value : nil
        }
    }

    public let id: String?
    public let name: String
    public let samples: [Sample]

    public init(_ name: String, samples: [Sample], id: String? = nil) {
        self.id = id
        self.name = name
        self.samples = samples
    }
}

extension ChartSeries.Sample: Equatable where Position: Equatable {}
extension ChartSeries: Equatable where Position: Equatable {}

public enum SeriesPlotStyle: Sendable {
    case groupedBars
    case stackedBars
    case horizontalBars(stacked: Bool = false)
    case line(interpolation: InterpolationMethod? = nil, area: Bool = false, minimumPointSpacing: CGFloat? = nil)
}

struct HistogramBin: Equatable, Identifiable, Sendable {
    let lowerBound: Double
    let upperBound: Double
    let count: Int
    var id: Double { lowerBound }

    var midpoint: Double { lowerBound / 2 + upperBound / 2 }
    var range: ClosedRange<Double> { lowerBound...upperBound }

    static func counts(_ samples: [Double], binCount: Int? = nil) -> [Self] {
        let finite = samples.filter(\.isFinite)
        return finite.minAndMax().map { low, high in
            let limit = Double.greatestFiniteMagnitude
            let padding = low == high ? max(0.5, abs(low) * 0.05) : 0
            let lower = max(-limit, low - padding)
            let upper = min(limit, high + padding)
            let candidates = thresholdCandidates(finite: finite, low: low, high: high, lower: lower, upper: upper, binCount: binCount)
            let start = min(lower, candidates.first ?? lower)
            let end = max(upper, candidates.last ?? upper)
            let thresholds = Array(chain(chain(CollectionOfOne(start), candidates), CollectionOfOne(end)).sorted().uniqued())
            let ranges = NumberBins(thresholds: thresholds)
            let last = ranges.endIndex - 1
            let counts = finite.reduce(into: Array(repeating: 0, count: ranges.count)) { counts, sample in
                let index = min(last, max(ranges.startIndex, ranges.index(for: sample)))
                counts[index - ranges.startIndex] += 1
            }
            return zip(ranges, counts).map { range, count in Self(lowerBound: range.lowerBound, upperBound: range.upperBound, count: count) }
        } ?? []
    }

    private static func thresholdCandidates(finite: [Double], low: Double, high: Double, lower: Double, upper: Double, binCount: Int?) -> [Double] {
        let span = upper - lower
        let magnitude = max(abs(low), abs(high))
        let resolution = max(low.ulp, high.ulp)
        let sampleCount = Double(finite.count)
        switch binCount {
        case _ where high == low.nextUp, nil where low == high: return []
        case let count?:
            let unit = NumberBins<Double>(range: 0...1, count: max(1, count))
            return unit.thresholds.dropFirst().dropLast().map { fraction in span.isFinite ? lower.addingProduct(span, fraction) : (lower * (1 - fraction)).addingProduct(upper, fraction) }
        case nil where span / sampleCount > max(resolution, Double.leastNormalMagnitude.squareRoot()) && magnitude < (Double.greatestFiniteMagnitude / (4 * sampleCount)).squareRoot():
            return NumberBins(data: finite).thresholds
        case nil:
            let origin = span.isFinite ? low : 0
            let scale = span.isFinite ? span : magnitude
            let values = finite.map { value in (value - origin) / scale }
            let normalized = NumberBins(data: values, minimumStride: resolution / scale)
            let limit = Double.greatestFiniteMagnitude
            return normalized.thresholds.map { value in min(limit, max(-limit, origin.addingProduct(value, scale))) }
        }
    }
}

public struct ActivityDay: Equatable, Sendable {
    public let date: Date
    public let level: Int
    public let accessibilityLabel: LocalizedStringResource?

    public init(_ date: Date, level: Int, accessibilityLabel: LocalizedStringResource? = nil) {
        self.date = date
        self.level = level
        self.accessibilityLabel = accessibilityLabel
    }
}

struct ActivityCell {
    let date: Date
    let week: Double
    let weekday: Int
    let color: Color
    let label: Text
    let value: Text
    let fillRatio: Double
    var start: Double { week + (1 - fillRatio) / 2 }
    var end: Double { week + (1 + fillRatio) / 2 }
}

struct ActivityCalendar: Equatable, Sendable {
    let calendar: Calendar
    let days: Range<Date>
    let weekCount: Int
    private let firstWeekCenter: Date

    init?(_ range: ClosedRange<Date>, calendar: Calendar) {
        switch (
            calendar.dateInterval(of: .day, for: range.lowerBound), calendar.dateInterval(of: .day, for: range.upperBound), calendar.dateInterval(of: .weekOfYear, for: range.lowerBound),
            calendar.dateInterval(of: .weekOfYear, for: range.upperBound)
        ) {
        case (let firstDay?, let lastDay?, let firstWeek?, let lastWeek?) where lastDay.end > firstDay.start:
            let lastCenter = lastWeek.start.addingTimeInterval(lastWeek.duration / 2)
            let offset = calendar.dateComponents([.weekOfYear], from: firstWeek.start, to: lastCenter).weekOfYear
            switch offset {
            case let weeks? where weeks >= 0 && weeks < Int.max:
                self.calendar = calendar
                days = firstDay.start..<lastDay.end
                firstWeekCenter = firstWeek.start.addingTimeInterval(firstWeek.duration / 2)
                weekCount = weeks + 1
            default: return nil
            }
        default: return nil
        }
    }

    func week(at index: Int) -> Range<Date>? {
        let center = (0..<weekCount).contains(index) ? calendar.date(byAdding: .weekOfYear, value: index, to: firstWeekCenter) : nil
        return center.flatMap { center in calendar.dateInterval(of: .weekOfYear, for: center) }.flatMap { week in
            let start = max(days.lowerBound, week.start)
            let end = min(days.upperBound, week.end)
            return start < end ? start..<end : nil
        }
    }

    func weekIndex(containing date: Date) -> Int? {
        switch (days.contains(date), calendar.dateInterval(of: .weekOfYear, for: date), calendar.dateInterval(of: .weekOfYear, for: firstWeekCenter)) {
        case (true, let selected?, let first?): calendar.dateComponents([.weekOfYear], from: first.start, to: selected.start).weekOfYear
        default: nil
        }
    }
}

struct SeriesChartModel<Position: Plottable & Sendable> where Position.PrimitivePlottable: Comparable & Hashable {
    struct Observation: Hashable {
        let position: Position.PrimitivePlottable
        let value: Double
        let series: String
        let name: String
        let run: Int
    }

    struct LineViewport {
        let positions: OrderedSet<Position.PrimitivePlottable>
        let ranks: [Int]
        let series: [(indices: Range<Int>, ascending: Bool?)]
        let values: ClosedRange<Double>
        let hasArea: Bool
    }

    struct LineMarks {
        let lines: [Observation]
        let gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)]
        let points: [Observation]
    }

    struct PlotAxis: Equatable, Sendable {
        let first: CGFloat
        let last: CGFloat
        let visible: ClosedRange<CGFloat>

        func viewportFraction(at domainFraction: CGFloat) -> CGFloat {
            let point = first.addingProduct(last - first, domainFraction)
            let width = visible.upperBound - visible.lowerBound
            return width > 0 && point.isFinite ? (point - visible.lowerBound) / width : domainFraction
        }
    }

    let observations: [Observation]
    let gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)]
    let readings: OrderedDictionary<Position.PrimitivePlottable, [Observation]>
    let categories: OrderedSet<Position.PrimitivePlottable>
    let extent: ClosedRange<Position.PrimitivePlottable>?
    let scrollDomain: (span: Double, minimumWidth: Double)?
    let points: [Observation]
    let lineViewport: LineViewport?
    let names: [String]
    let labels: [String: String]
    var seriesCount: Int { names.count }
    let verticalDomain: Bool
    static var isCategorical: Bool { Position.PrimitivePlottable.self == String.self }

    init(_ series: [ChartSeries<Position>], style: SeriesPlotStyle, baseline: Double?, showsExtrema: Bool) {
        let (isLine, spacingInPoints): (Bool, CGFloat?) =
            switch style {
            case .line(_, _, let spacing): (true, spacing.flatMap { value in value.isFinite && value > 0 ? value : nil })
            default: (false, nil)
            }
        let hasMissing = series.lazy.flatMap(\.samples).contains { sample in sample.position != nil && sample.value == nil }
        let built = Self.buildRuns(series, isLine: isLine)
        let verticalDomain: Bool =
            switch style {
            case .horizontalBars: true
            case .groupedBars, .stackedBars, .line: false
            }
        let isCategorical = verticalDomain || Self.isCategorical
        let supplied = Array(series.lazy.flatMap(\.samples).compactMap { sample in sample.position?.primitivePlottable })
        let grouped = OrderedDictionary(grouping: built.observations, by: \.position)
        let categories = isCategorical ? OrderedSet(isLine && hasMissing ? supplied : grouped.keys.elements) : []
        let readingOrder = isCategorical ? categories.elements : grouped.keys.sorted()
        let readings = OrderedDictionary(uniqueKeysWithValues: readingOrder.lazy.compactMap { key in grouped[key].map { (key, $0) } })
        let extent = isLine && !isCategorical ? supplied.minAndMax().flatMap { first, last in first < last ? first...last : nil } : nil
        let scrollDomain = Self.computeScrollDomain(spacingInPoints: spacingInPoints, categories: categories, extent: extent, keys: readings.keys)
        let viewportArea: Bool? =
            switch style {
            case .line(_, let area, _): area
            default: nil
            }
        let extrema = viewportArea != nil || (showsExtrema && isLine) ? built.observations.minAndMax { lhs, rhs in lhs.value < rhs.value } : nil
        let points = Self.collectHighlightPoints(isolated: built.isolated, extrema: showsExtrema && isLine ? extrema : nil)

        self.observations = built.observations
        self.gaps = built.gaps
        self.readings = readings
        self.categories = categories
        self.extent = extent
        self.scrollDomain = scrollDomain
        self.points = points
        let legend = built.seriesRanges.map { range in
            let sample = built.observations[range.lowerBound]
            return (sample.series, sample.name)
        }
        self.names = legend.map(\.0)
        self.labels = Dictionary(uniqueKeysWithValues: legend)
        self.verticalDomain = verticalDomain
        self.lineViewport = Self.makeLineViewport(
            area: viewportArea, extrema: extrema, categories: categories, readings: readings, observations: built.observations, seriesRanges: built.seriesRanges, baseline: baseline)
    }

    func nearest<Distance: Comparable>(partitioningAt boundary: (Position.PrimitivePlottable) -> Bool, distance: (Position.PrimitivePlottable) -> Distance?) -> Position.PrimitivePlottable? {
        let keys = readings.keys
        let index = keys.partitioningIndex(where: boundary)
        let candidates = keys[((index - 1)..<(index + 1)).clamped(to: keys.indices)]
        let measured: [(position: Position.PrimitivePlottable, distance: Distance)] = candidates.compactMap { position in distance(position).map { (position, $0) } }
        return measured.min { lhs, rhs in lhs.distance < rhs.distance }?.position
    }

    static func distance(from start: Position.PrimitivePlottable, to end: Position.PrimitivePlottable) -> Double? {
        switch (start, end) {
        case (let start as Date, let end as Date): end.timeIntervalSince(start)
        case (let start as any BinaryFloatingPoint, let end as any BinaryFloatingPoint): Double(end) - Double(start)
        case (let start as any BinaryInteger, let end as any BinaryInteger): Self.integerDistance(from: start, to: end)
        default: nil
        }
    }

    private static func integerDistance(from start: any BinaryInteger, to end: any BinaryInteger) -> Double {
        switch (Int128(exactly: start), Int128(exactly: end)) {
        case (let lower?, let upper?):
            let (difference, overflows) = upper.subtractingReportingOverflow(lower)
            return overflows ? Double(upper) - Double(lower) : Double(difference)
        default: return Double(end) - Double(start)
        }
    }

    private static func buildRuns(
        _ series: [ChartSeries<Position>], isLine: Bool
    ) -> (observations: [Observation], isolated: [Observation], gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)], seriesRanges: [Range<Int>]) {
        let populated = series.compactMap { item -> (id: String, name: String, runs: [ArraySlice<ChartSeries<Position>.Sample>])? in
            let runs = item.samples.split { sample in sample.value == nil }
            return runs.isEmpty ? nil : (item.id ?? item.name, item.name, runs)
        }
        let usedLabels = Set(populated.lazy.map(\.id))
        let nameGroups = Dictionary(grouping: populated.indices, by: { populated[$0].id })
        let assigned = Dictionary(
            uniqueKeysWithValues: nameGroups.flatMap { name, indices in
                let alternatives = sequence(first: 2) { $0 + 1 }.lazy.map { "\(name) (\($0))" }.filter { !usedLabels.contains($0) }
                return Array(zip(indices, chain(CollectionOfOne(name), alternatives)))
            })
        let runStarts = populated.lazy.map(\.runs.count).reductions(Int.zero, +)
        let namedRuns = zip(populated.indices, runStarts).map { index, firstRun -> [[Observation]] in
            let (id, name, runs) = populated[index]
            let seriesID = assigned[index] ?? id
            return runs.enumerated().map { offset, samples in
                samples.compactMap { sample in
                    switch (sample.position, sample.value) {
                    case (let position?, let value?): Observation(position: position.primitivePlottable, value: value, series: seriesID, name: name, run: firstRun + offset)
                    default: nil
                    }
                }
            }
        }
        let counts = namedRuns.lazy.map { runs in runs.reduce(0) { count, run in count + run.count } }
        let ranges = counts.reductions(Int.zero, +).adjacentPairs().map { start, end in start..<end }
        let observations = namedRuns.flatMap { runs in runs.joined() }
        let isolated = isLine ? namedRuns.flatMap { runs in runs.compactMap { run in run.count == 1 ? run.first : nil } } : []
        let gaps =
            isLine
            ? namedRuns.flatMap { runs in
                runs.adjacentPairs().flatMap { previous, current -> [(Position.PrimitivePlottable, Double, Int)] in
                    switch (previous.last, current.first) {
                    case (let last?, let first?): [(last.position, last.value, first.run), (first.position, first.value, first.run)]
                    default: []
                    }
                }
            } : []
        return (observations, isolated, gaps, Array(ranges))
    }

    private static func computeScrollDomain(
        spacingInPoints: CGFloat?, categories: OrderedSet<Position.PrimitivePlottable>, extent: ClosedRange<Position.PrimitivePlottable>?, keys: OrderedSet<Position.PrimitivePlottable>
    ) -> (span: Double, minimumWidth: Double)? {
        spacingInPoints.flatMap { points in
            let domain: (span: Double, minimumWidth: Double)? =
                switch (categories.count > 1, extent) {
                case (true, _): (Double(categories.count), Double(categories.count) * Double(points))
                case (false, let extent?): continuousScrollDomain(extent, at: Double(points), keys: keys)
                case (false, nil): nil
                }
            return switch domain {
            case let candidate? where candidate.span.isFinite && candidate.minimumWidth.isFinite && candidate.span > 0 && candidate.minimumWidth > 0: candidate
            default: nil
            }
        }
    }

    private static func continuousScrollDomain(
        _ extent: ClosedRange<Position.PrimitivePlottable>, at spacing: Double, keys: OrderedSet<Position.PrimitivePlottable>
    ) -> (span: Double, minimumWidth: Double)? {
        let span = distance(from: extent.lowerBound, to: extent.upperBound)
        let step = keys.adjacentPairs().lazy.compactMap { leading, trailing in distance(from: leading, to: trailing) }.min()
        return switch (span, step) {
        case (let span?, let step?) where step > 0: (span, span / step * spacing)
        default: nil
        }
    }

    private static func collectHighlightPoints(isolated: [Observation], extrema: (min: Observation, max: Observation)?) -> [Observation] {
        extrema.map { samples in
            let endpoints = samples.min.value == samples.max.value ? [samples.min] : [samples.min, samples.max]
            let markedRuns = Set(isolated.lazy.map(\.run))
            return isolated + endpoints.filter { observation in !markedRuns.contains(observation.run) }
        } ?? isolated
    }

    private static func makeLineViewport(
        area: Bool?, extrema: (min: Observation, max: Observation)?, categories: OrderedSet<Position.PrimitivePlottable>, readings: OrderedDictionary<Position.PrimitivePlottable, [Observation]>,
        observations: [Observation], seriesRanges: [Range<Int>], baseline: Double?
    ) -> LineViewport? {
        switch (area, extrema) {
        case (let area?, let extrema?):
            let positions = categories.isEmpty ? readings.keys : categories
            let ranks = observations.map { observation in positions.firstIndex(of: observation.position) ?? positions.startIndex }
            let orderedSeries = seriesRanges.map { indices -> (Range<Int>, Bool?) in
                let series = ranks[indices]
                let ascending = (series.first ?? 0) <= (series.last ?? 0)
                let ordered = series.adjacentPairs().allSatisfy { earlier, later in ascending ? earlier <= later : earlier >= later }
                return (indices, ordered ? ascending : nil)
            }
            let validBaseline = baseline.flatMap { value in value.isFinite ? value : nil }
            let lower = min(extrema.min.value, validBaseline ?? extrema.min.value)
            let upper = max(extrema.max.value, validBaseline ?? extrema.max.value)
            return LineViewport(positions: positions, ranks: ranks, series: orderedSeries, values: area ? min(0, lower)...max(0, upper) : lower...upper, hasArea: area)
        default: return nil
        }
    }

    func lineMarks(
        _ viewport: LineViewport, visible: Range<Int>?, axis: PlotAxis?, containerWidth: CGFloat, pixelLength: CGFloat, preservesTangents: Bool, maximumMarks: Int?,
        defaultBudget: Int = ChartStyle.standard.defaultMarkBudget
    ) -> LineMarks {
        let pixels = Int(exactly: (containerWidth / pixelLength).rounded(.up))
        let budget = max(1, maximumMarks ?? pixels.flatMap { $0 > 0 ? $0 : nil } ?? defaultBudget)
        let neighbors = preservesTangents ? 2 : 1
        let slices = viewport.series.map { indices, ascending -> (indices: Range<Int>, ordered: Bool) in
            let ranks = viewport.ranks[indices]
            switch (visible, ascending, ranks.first, ranks.last) {
            case (let visible?, _?, let first?, let last?) where max(first, last) < visible.lowerBound || min(first, last) >= visible.upperBound: return (indices.lowerBound..<indices.lowerBound, true)
            case (let visible?, let isAscending?, _, _):
                let first = ranks.partitioningIndex { rank in isAscending ? rank >= visible.lowerBound : rank < visible.upperBound }
                let last = ranks[first...].partitioningIndex { rank in isAscending ? rank >= visible.upperBound : rank < visible.lowerBound }
                return (max(indices.lowerBound, first - neighbors)..<min(indices.upperBound, last + neighbors), true)
            default: return (indices, ascending != nil)
            }
        }
        let candidates = slices.flatMap { indices, ordered in
            switch visible {
            case let visible? where !ordered:
                return indices.filter { index in
                    let nearby = (index - min(neighbors, index - indices.lowerBound))...(index + min(neighbors, indices.upperBound - 1 - index))
                    return viewport.ranks[nearby].minAndMax().map { low, high in low < visible.upperBound && high >= visible.lowerBound } ?? false
                }
            default: return Array(indices)
            }
        }
        let start = viewport.positions.first
        let span = start.flatMap { first in viewport.positions.last.flatMap { Self.distance(from: first, to: $0) } }
        let project: (Int) -> CGFloat = { index in
            let rank = viewport.ranks[index]
            let ordinal = CGFloat(rank) / CGFloat(max(1, viewport.positions.count - 1))
            let fraction: CGFloat =
                switch (start, span) {
                case (let start?, let span?) where span.isFinite && span > 0:
                    Self.distance(from: start, to: viewport.positions[rank]).map { offset in offset.isFinite ? CGFloat(offset / span) : ordinal } ?? ordinal
                default: ordinal
                }
            return axis?.viewportFraction(at: fraction) ?? fraction
        }
        let gapPairs = candidates.adjacentPairs().compactMap { first, second -> (first: Int, second: Int, midpoint: CGFloat, width: CGFloat)? in
            let earlier = observations[first]
            let later = observations[second]
            switch later.run {
            case earlier.run: return nil
            case _ where second == first + 1 && earlier.series == later.series:
                let left = project(first)
                let right = project(second)
                let low = max(0, min(left, right))
                let high = min(1, max(left, right))
                return high >= low && (high > low || earlier.value != later.value) ? (first, second, (low + high) / 2, high - low) : nil
            default: return nil
            }
        }
        let chordCost = viewport.hasArea ? 2 : 1
        let additionalBridges = candidates.count <= budget / chordCost ? (budget - candidates.count * chordCost) / 2 : 0
        let gapLimit = budget >= 4 ? max(additionalBridges, 1, budget / (2 + 2 * chordCost)) : 0
        let bridges = Self.representatives(gapPairs, across: gapLimit, at: \.midpoint) { bucket in bucket.max { left, right in left.width < right.width }.map { [$0] } ?? [] }
        let gapEndpoints = OrderedSet(bridges.flatMap { [$0.first, $0.second] })
        let readingBudget = budget - 2 * bridges.count
        let sampleLimit = max(1, readingBudget / chordCost, gapEndpoints.count)
        let selected = candidates.count <= sampleLimit ? candidates : decimate(candidates, to: sampleLimit, neighbors: neighbors, endpoints: gapEndpoints, project: project)
        let sourcePoints = Set(points)
        let sampledRuns = selected.chunked(by: { first, second in observations[first].run == observations[second].run })
        let (isolated, connected) = sampledRuns.partitioned { $0.count > 1 }
        let lines = connected.flatMap { $0.map { observations[$0] } }
        let singletons = isolated.compactMap { run in run.first.map { observations[$0] } }
        let pointRoom = readingBudget - lines.count * chordCost - singletons.count
        let points = singletons + Self.spread(lines.filter(sourcePoints.contains), across: max(0, pointRoom))
        let gaps = bridges.flatMap { bridge in [bridge.first, bridge.second].map { index in (observations[index].position, observations[index].value, observations[bridge.second].run) } }
        return LineMarks(lines: lines, gaps: gaps, points: points)
    }

    private func decimate(_ candidates: [Int], to limit: Int, neighbors: Int, endpoints: OrderedSet<Int>, project: (Int) -> CGFloat) -> [Int] {
        let byValue: (Int, Int) -> Bool = { first, second in observations[first].value < observations[second].value }
        let landmarks = OrderedSet(chain(endpoints, [candidates.first, candidates.last].compactMap(\.self))).prefix(limit)
        let runs = candidates.chunked(on: { observations[$0].run })
        let boundaries = Array(runs.flatMap { _, run in chain(run.prefix(neighbors), run.suffix(neighbors)) }.uniqued().filter { !landmarks.contains($0) })
        let limits = chain(landmarks, Self.representatives(boundaries, across: limit - landmarks.count, at: project) { $0.first.map { [$0] } ?? [] })
        let extrema = candidates.minAndMax(by: byValue)
        let anchors = OrderedSet(chain(limits, [extrema?.min, extrema?.max].compactMap(\.self)).uniqued().prefix(limit))
        let room = limit - anchors.count
        let interior = candidates.filter { !anchors.contains($0) }
        let turningPoints = runs.flatMap { _, run in
            run.windows(ofCount: 3).compactMap { window -> Int? in
                let previous = window[window.startIndex]
                let middle = window[window.startIndex + 1]
                let next = window[window.startIndex + 2]
                let turns = byValue(previous, middle) && byValue(next, middle) || byValue(middle, previous) && byValue(middle, next)
                return turns && !anchors.contains(middle) ? middle : nil
            }
        }
        let detail: [Int]
        switch turningPoints.count {
        case ...room:
            let turns = Set(turningPoints)
            detail = turningPoints + Self.representatives(interior.filter { !turns.contains($0) }, across: room - turningPoints.count, at: project) { [$0[$0.count / 2]] }
        default:
            let peaks = Self.representatives(interior, across: room, at: project, perBucket: 2) { group in
                group.minAndMax(by: byValue).map { extrema in byValue(extrema.min, extrema.max) ? [extrema.min, extrema.max] : [group[group.count / 2]] } ?? []
            }
            let selected = Set(peaks)
            let turns = turningPoints.filter { !selected.contains($0) }
            detail = peaks + Self.spread(turns, across: room - peaks.count)
        }
        return (anchors.elements + detail).sorted()
    }

    private static func representatives<Item>(_ items: [Item], across count: Int, at project: (Item) -> CGFloat, perBucket: Int = 1, choose: ([Item]) -> [Item]) -> [Item] {
        switch (items.count, count) {
        case (_, 0), (0, _): return []
        case (let size, let count) where size <= count: return items
        default:
            let buckets = max(1, count / perBucket)
            let groups = Dictionary(grouping: items) { item in
                let fraction = project(item)
                return fraction.isFinite ? min(buckets - 1, Int((min(1, max(0, fraction)) * CGFloat(buckets)).rounded(.down))) : 0
            }
            return Array(groups.sorted { lhs, rhs in lhs.key < rhs.key }.flatMap { group in choose(group.value) }.prefix(count))
        }
    }

    private static func spread<Item>(_ items: [Item], across count: Int) -> [Item] {
        switch (items.count, count) {
        case (_, 0), (0, _): []
        case (let size, let count) where size <= count: items
        case (_, 1): [items[items.count / 2]]
        default: (0..<count).map { index in items[Int((Double(index) * Double(items.count - 1) / Double(count - 1)).rounded())] }
        }
    }
}

struct ChartPlotFrames: Equatable {
    let plot: CGRect
    let container: CGRect

    func plotPoint(at location: CGPoint) -> CGPoint { CGPoint(x: location.x + container.minX - plot.minX, y: location.y + container.minY - plot.minY) }
}

// --- [SERVICES] ------------------------------------------------------------------------

@MainActor @Observable final class ChartPlotPointer { var location: CGPoint? }

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry var chartPlotPointer: ChartPlotPointer? }

extension View { func chartPlotHover(_ isInteractive: Bool) -> some View { modifier(ChartPlotHover(isInteractive: isInteractive)) } }

// --- [COMPOSITION] ---------------------------------------------------------------------

struct ChartInspectionCallout<Body: View>: View {
    @Environment(\.theme) private var theme
    let heading: Text
    let content: Body

    init(heading: Text, @ViewBuilder content: () -> Body) {
        self.heading = heading
        self.content = content()
    }

    var body: some View {
        let shape = theme.surfaceShape(.control)
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            heading.fontWeight(.semibold).foregroundStyle(theme.colors.primary)
            content.foregroundStyle(theme.colors.secondary)
        }.font(theme.typography.caption.monospacedDigit()).padding(theme.spacing.sm).surface(.panel, in: shape).allowsHitTesting(false).accessibilityHidden(true)
    }
}

struct ChartPlotHoverOverlay<Revision: Equatable>: View {
    let proxy: ChartProxy
    let revision: Revision
    let onFramesChange: (ChartPlotFrames?) -> Void
    let onHover: (CGPoint?, ChartPlotFrames?) -> Void

    @Environment(\.chartPlotPointer) private var pointer

    private struct Projection: Equatable {
        let location: CGPoint?
        let frames: ChartPlotFrames?
        let revision: Revision
    }

    var body: some View {
        GeometryReader { geometry in
            let frames = proxy.plotFrame.map { anchor in ChartPlotFrames(plot: geometry[anchor], container: geometry[proxy.plotContainerFrame ?? anchor]) }
            let container = frames?.container ?? .zero
            let location = pointer?.location.map { point in CGPoint(x: point.x - container.minX, y: point.y - container.minY) }
            Color.clear.onChange(of: frames, initial: true) { onFramesChange(frames) }.onChange(of: Projection(location: location, frames: frames, revision: revision), initial: true) { _, current in
                let point = current.location.flatMap { CGRect(origin: .zero, size: container.size).contains($0) ? $0 : nil }
                onHover(point, current.frames)
            }
        }.allowsHitTesting(false).accessibilityHidden(true)
    }
}

private struct ChartPlotHover: ViewModifier {
    let isInteractive: Bool

    @Environment(\.appearsActive) private var appearsActive
    @State private var pointer = ChartPlotPointer()

    func body(content: Content) -> some View {
        content.environment(\.chartPlotPointer, pointer).onPointerSample(isEnabled: isInteractive && appearsActive) { sample in pointer.location = sample.isInside ? sample.location : nil }
    }
}

struct ChartAppearance: ViewModifier {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength

    let series: [String]
    let overrides: [String: Color]
    let showsAxes: Bool
    var labels: [String: String]?
    var xLabel: (@MainActor (AxisValue) -> Text?)?
    var yLabel: (@MainActor (AxisValue) -> Text?)?

    private var colors: [Color] {
        let palette = theme.colors.chartSeries
        return (palette.isEmpty ? [theme.colors.accent] : palette).map { color in color.color(for: colorScheme, contrast: contrast).swiftUIColor }
    }

    func body(content: Content) -> some View {
        let palette = colors
        let axisStroke = showsAxes ? StrokeStyle(lineWidth: hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast, multiplier: chartStyle.axisLineWidthMultiplier)) : nil
        let range = series.map { id in
            let slot = id.utf8.reduce(UInt64.zero) { sum, byte in (sum &* 31) &+ UInt64(byte) } % UInt64(palette.count)
            return overrides[id] ?? palette[Int(slot)]
        }
        return chart(content, palette: palette, range: range).chartXAxis {
            axisStroke.map { stroke in
                AxisMarks { tick in
                    AxisGridLine(stroke: stroke).foregroundStyle(theme.colors.borderSubtle)
                    AxisTick(stroke: stroke).foregroundStyle(theme.colors.border)
                    switch xLabel?(tick) {
                    case let text?: AxisValueLabel { text.font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                    case nil: AxisValueLabel().font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                    }
                }
            }
        }.chartYAxis {
            axisStroke.map { stroke in
                AxisMarks { tick in
                    AxisGridLine(stroke: stroke).foregroundStyle(theme.colors.borderSubtle)
                    switch yLabel?(tick) {
                    case let text?: AxisValueLabel { text.font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                    case nil: AxisValueLabel().font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                    }
                }
            }
        }.background(theme.colors.canvas)
    }

    @ViewBuilder private func chart(_ content: Content, palette: [Color], range: [Color]) -> some View {
        let styled = styled(content, colors: palette, range: range)
        switch labels {
        case let labels? where !labels.isEmpty:
            styled.chartLegend(position: .bottom, alignment: .leading) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.spacing.sm) { legend(labels, colors: range) }
                    VStack(alignment: .leading, spacing: theme.spacing.xxs) { legend(labels, colors: range) }
                }
            }
        case .some: styled.chartLegend(.hidden)
        case nil: styled
        }
    }

    private func legend(_ labels: [String: String], colors: [Color]) -> some View {
        let indicatorSize = chartStyle.legendIndicatorSize ?? theme.spacing.xs
        return ForEach(Array(zip(series, colors)), id: \.0) { id, color in
            HStack(spacing: theme.spacing.xxs) {
                Circle().fill(color).frame(width: indicatorSize, height: indicatorSize).accessibilityHidden(true)
                Text(verbatim: labels[id] ?? id).font(theme.typography.caption)
            }
        }
    }

    @ViewBuilder private func styled(_ content: Content, colors: [Color], range: [Color]) -> some View {
        switch series {
        case []: content.chartForegroundStyleScale(range: colors).foregroundStyle(colors[0])
        default: content.chartForegroundStyleScale(domain: series, range: range).foregroundStyle(colors[0])
        }
    }
}

extension View {
    public func chartAppearance(series: [String] = [], colors: [String: Color] = [:], showsAxes: Bool = true) -> some View {
        modifier(ChartAppearance(series: Array(series.uniqued()), overrides: colors, showsAxes: showsAxes))
    }
}
