internal import Algorithms
public import Charts
internal import Foundation
internal import Interface
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum ChartProbeOutcome<Position, Value> {
    case hit(position: Position, value: Value)
    case missing(position: Position)
    case outOfRange
}

extension ChartProbeOutcome: Equatable where Position: Equatable, Value: Equatable {}
extension ChartProbeOutcome: Sendable where Position: Sendable, Value: Sendable {}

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

    public let id: Int?
    public let name: String
    public let samples: [Sample]
    public let style: ChartSeriesStyle?

    public init(_ name: String, samples: [Sample], id: Int? = nil, style: ChartSeriesStyle? = nil) {
        self.id = id
        self.name = name
        self.samples = samples
        self.style = style
    }
}

extension ChartSeries.Sample: Equatable where Position: Equatable {}
extension ChartSeries: Equatable where Position: Equatable {}

public enum SeriesPlotStyle: Sendable {
    case bars(axis: Axis = .vertical, stacking: MarkStackingMethod? = nil)
    case line(interpolation: InterpolationMethod? = nil, area: Bool = false, minimumPointSpacing: CGFloat? = nil)
}

struct SeriesChartModel<Position: Plottable & Sendable> where Position.PrimitivePlottable: Comparable & Hashable {
    struct Observation: Hashable {
        let position: Position.PrimitivePlottable
        let value: Double
        let series: Int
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
    let allPositions: OrderedSet<Position.PrimitivePlottable>
    let missingPositions: Set<Position.PrimitivePlottable>
    let categories: OrderedSet<Position.PrimitivePlottable>
    let extent: ClosedRange<Position.PrimitivePlottable>?
    let valueRange: ClosedRange<Double>?
    let scrollDomain: (span: Double, minimumWidth: Double)?
    let points: [Observation]
    let lineViewport: LineViewport?
    let labels: OrderedDictionary<Int, String>
    let seriesStyles: OrderedDictionary<Int, ChartSeriesStyle>
    let verticalDomain: Bool

    init(_ series: [ChartSeries<Position>], style: SeriesPlotStyle, baseline: Double?, showsExtrema: Bool) {
        let (isLine, spacingInPoints): (Bool, CGFloat?) =
            switch style {
            case .line(_, _, let spacing): (true, spacing.flatMap { value in value.isFinite && value > 0 ? value : nil })
            default: (false, nil)
            }
        let built = Self.buildRuns(series, isLine: isLine)
        let verticalDomain: Bool =
            switch style {
            case .bars(let axis, _): axis == .horizontal
            case .line: false
            }
        let isCategorical = verticalDomain || Self.isCategorical
        let supplied = Array(series.lazy.flatMap(\.samples).compactMap { sample in sample.position?.primitivePlottable })
        let grouped = OrderedDictionary(grouping: built.observations, by: \.position)
        let categories = isCategorical ? OrderedSet(supplied) : []
        let readingOrder = isCategorical ? categories.elements : grouped.keys.sorted()
        let readings = OrderedDictionary(uniqueKeysWithValues: readingOrder.lazy.compactMap { key in grouped[key].map { (key, $0) } })
        let orderedAll = isCategorical ? OrderedSet(supplied) : OrderedSet(supplied.sorted())
        let missingSet = Set(orderedAll.filter { readings[$0] == nil })
        let extent = isLine && !isCategorical ? supplied.minAndMax().flatMap { first, last in first < last ? first...last : nil } : nil
        let scrollDomain = Self.computeScrollDomain(spacingInPoints: spacingInPoints, categories: categories, extent: extent, keys: readings.keys)
        let viewportArea: Bool? =
            switch style {
            case .line(_, let area, _): area
            default: nil
            }
        let extrema = built.observations.minAndMax { lhs, rhs in lhs.value < rhs.value }
        let points = Self.collectHighlightPoints(isolated: built.isolated, extrema: showsExtrema && isLine ? extrema : nil)
        let validBaseline = baseline.flatMap { value in value.isFinite ? value : nil }
        let resolvedValueRange: ClosedRange<Double>? = extrema.map { pair in
            let lower = min(pair.min.value, validBaseline ?? pair.min.value)
            let upper = max(pair.max.value, validBaseline ?? pair.max.value)
            let includeZero = viewportArea == true || !isLine
            return includeZero ? min(0, lower)...max(0, upper) : lower...upper
        }

        self.observations = built.observations
        self.gaps = built.gaps
        self.readings = readings
        self.allPositions = orderedAll
        self.missingPositions = missingSet
        self.categories = categories
        self.extent = extent
        self.valueRange = resolvedValueRange
        self.scrollDomain = scrollDomain
        self.points = points
        self.labels = OrderedDictionary(
            uniqueKeysWithValues: built.seriesRanges.map { range in
                let sample = built.observations[range.lowerBound]
                return (sample.series, sample.name)
            })
        self.seriesStyles = built.seriesStyles
        self.verticalDomain = verticalDomain
        self.lineViewport = Self.makeLineViewport(
            area: viewportArea, extrema: extrema, categories: categories, readings: readings, observations: built.observations, seriesRanges: built.seriesRanges, baseline: baseline)
    }

    static var isCategorical: Bool { Position.PrimitivePlottable.self == String.self }

    var navigationPositions: OrderedSet<Position.PrimitivePlottable> { allPositions }

    private static func buildRuns(
        _ series: [ChartSeries<Position>], isLine: Bool
    ) -> (
        observations: [Observation], isolated: [Observation], gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)], seriesRanges: [Range<Int>],
        seriesStyles: OrderedDictionary<Int, ChartSeriesStyle>
    ) {
        let reserved = Dictionary(series.enumerated().compactMap { index, item in item.id.map { ($0, index) } }, uniquingKeysWith: { first, _ in first })
        let available = (0...).lazy.filter { reserved[$0] == nil }
        let populated = zip(series.enumerated(), available).compactMap { entry, fallback -> (id: Int, name: String, style: ChartSeriesStyle?, runs: [ArraySlice<ChartSeries<Position>.Sample>])? in
            let (index, item) = entry
            let runs = item.samples.split { sample in sample.value == nil }
            let id = item.id.flatMap { reserved[$0] == index ? $0 : nil } ?? fallback
            return runs.isEmpty ? nil : (id, item.name, item.style, runs)
        }
        let styles = OrderedDictionary(uniqueKeysWithValues: populated.compactMap { entry in entry.style.map { (entry.id, $0) } })
        let runStarts = populated.lazy.map(\.runs.count).reductions(Int.zero, +)
        let namedRuns = zip(populated, runStarts).map { entry, firstRun -> [[Observation]] in
            let (id, name, _, runs) = entry
            return runs.enumerated().map { offset, samples in
                samples.compactMap { sample in
                    switch (sample.position, sample.value) {
                    case (let position?, let value?): Observation(position: position.primitivePlottable, value: value, series: id, name: name, run: firstRun + offset)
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
        return (observations, isolated, gaps, Array(ranges), styles)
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

    // --- [SCROLLING]

    func visibleLength(in width: CGFloat, limit: CGFloat) -> Double? {
        scrollDomain.flatMap { domain in
            let length = Double(width) / min(domain.minimumWidth, Double(limit)) * domain.span
            return length > 0 && length < domain.span ? length : nil
        }
    }

    // --- [INSPECTION]

    func probe(at position: Position.PrimitivePlottable) -> ChartProbeOutcome<Position.PrimitivePlottable, [Observation]> {
        switch (readings[position], missingPositions.contains(position)) {
        case (let values?, _): return .hit(position: position, value: values)
        case (nil, true): return .missing(position: position)
        case (nil, false):
            let inRange: Bool =
                switch (categories.isEmpty, extent) {
                case (false, _): categories.contains(position)
                case (true, let bounds?): bounds.contains(position)
                case (true, nil): readings.keys.first.map { first in readings.keys.last.map { last in (first...last).contains(position) } ?? false } ?? false
                }
            let matched = inRange ? nearest(in: navigationPositions, partitioningAt: { $0 >= position }, distance: { candidate in Self.distance(from: position, to: candidate).map(abs) }) : nil
            return matched.map { key in readings[key].map { .hit(position: key, value: $0) } ?? .missing(position: key) } ?? .outOfRange
        }
    }

    func nearest<Distance: Comparable>(
        in keys: OrderedSet<Position.PrimitivePlottable>, partitioningAt boundary: (Position.PrimitivePlottable) -> Bool, distance: (Position.PrimitivePlottable) -> Distance?
    ) -> Position.PrimitivePlottable? {
        let index = keys.partitioningIndex(where: boundary)
        let candidates = keys[((index - 1)..<(index + 1)).clamped(to: keys.indices)]
        let measured: [(position: Position.PrimitivePlottable, distance: Distance)] = candidates.compactMap { position in distance(position).map { (position, $0) } }
        return measured.min { lhs, rhs in lhs.distance < rhs.distance }?.position
    }

    func accessibilityProjection(
        positionTitle: LocalizedStringResource, valueTitle: LocalizedStringResource, locale: Locale, calendar: Calendar, valueGuides: [Double], valueDomain: ClosedRange<Double>? = nil,
        layoutDirection: LayoutDirection, isContinuous: Bool
    ) -> ChartAccessibilityProjection {
        let posName = positionTitle.resolved(in: locale)
        let valName = valueTitle.resolved(in: locale)
        let baseRange = valueRange ?? 0...1
        let lower = min(baseRange.lowerBound, valueGuides.min() ?? baseRange.lowerBound)
        let upper = max(baseRange.upperBound, valueGuides.max() ?? baseRange.upperBound)
        return ChartAccessibilityProjection(title: posName, yAxisTitle: valName, yRange: valueDomain ?? lower...upper, locale: locale, layoutDirection: layoutDirection) {
            let positions = navigationPositions
            let xAxis: ChartAccessibilityProjection.XAxis
            let projected: [(position: Position.PrimitivePlottable, x: ChartAccessibilityProjection.XValue)]
            let dateStyle = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
            switch (categories.isEmpty, positions.first, positions.last) {
            case (true, let start?, let end?) where Self.distance(from: start, to: end)?.isFinite == true:
                let length = Self.distance(from: start, to: end) ?? 0
                let format: @Sendable (Double) -> String
                switch start {
                case let date as Date: format = { offset in date.addingTimeInterval(offset).formatted(dateStyle) }
                default:
                    let origin: Double =
                        switch start {
                        case let number as any BinaryFloatingPoint: Double(number)
                        case let integer as any BinaryInteger: Double(integer)
                        default: 0
                        }
                    format = { offset in (origin + offset).formatted(.number.locale(locale)) }
                }
                xAxis = .numeric(title: posName, range: 0...max(0, length), format: format)
                projected = positions.compactMap { position in Self.distance(from: start, to: position).map { distance in (position, .numeric(distance)) } }
            default:
                let named = positions.map { position in
                    let name: String =
                        switch position {
                        case let date as Date: date.formatted(dateStyle)
                        case let number as any BinaryFloatingPoint: Double(number).formatted(.number.locale(locale))
                        case let integer as any BinaryInteger: Double(integer).formatted(.number.locale(locale))
                        default: String(describing: position)
                        }
                    return (position: position, name: name)
                }
                xAxis = .categorical(title: posName, categories: named.map(\.name))
                projected = named.map { position, name in (position, .category(name)) }
            }
            let bySeries = Dictionary(grouping: observations, by: \.series)
            let seriesDescriptors = labels.map { id, name in
                let values = Dictionary((bySeries[id] ?? []).lazy.map { ($0.position, $0.value) }, uniquingKeysWith: { _, latest in latest })
                let points = projected.map { position, x in ChartAccessibilityProjection.Point(x: x, y: values[position]) }
                return ChartAccessibilityProjection.Series(name: name, isContinuous: isContinuous && points.count > 1, points: points)
            }
            return (xAxis, seriesDescriptors)
        }
    }

    // --- [LINE_SAMPLING]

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

extension SeriesChartModel.Observation: Sendable where Position.PrimitivePlottable: Sendable {}
