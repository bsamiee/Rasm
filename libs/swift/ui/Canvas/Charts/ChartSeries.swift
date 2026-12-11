internal import Algorithms
internal import Appearance
public import Charts
public import Foundation
package import OrderedCollections
internal import Interaction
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

    public let name: String
    public let samples: [Sample]

    public init(_ name: String, samples: [Sample]) {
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

public struct HistogramBin: Equatable, Identifiable, Sendable {
    public let lowerBound: Double
    public let upperBound: Double
    public let count: Int
    public var id: Double { lowerBound }

    public static func counts(_ samples: [Double], binCount: Int? = nil) -> [Self] {
        let finite = samples.filter(\.isFinite)
        guard let (low, high) = finite.minAndMax() else { return [] }
        let limit = Double.greatestFiniteMagnitude
        let padding = low == high ? max(0.5, abs(low) * 0.05) : 0
        let lower = max(-limit, low - padding)
        let upper = min(limit, high + padding)
        let span = upper - lower
        let candidates = thresholdCandidates(finite: finite, low: low, high: high, lower: lower, upper: upper, span: span, limit: limit, binCount: binCount)
        let start = min(lower, candidates.first ?? lower)
        let thresholds = chain(candidates, CollectionOfOne(upper)).reduce(into: [start]) { acc, candidate in
            if candidate > (acc.last ?? start) { acc.append(candidate) }
        }
        let ranges = NumberBins(thresholds: thresholds)
        let last = ranges.endIndex - 1
        let counts = finite.reduce(into: Array(repeating: 0, count: ranges.count)) { acc, sample in
            let index = min(last, max(ranges.startIndex, ranges.index(for: sample)))
            acc[index - ranges.startIndex] += 1
        }
        return zip(ranges, counts).map { range, count in
            Self(lowerBound: range.lowerBound, upperBound: range.upperBound, count: count)
        }
    }

    private static func thresholdCandidates(
        finite: [Double],
        low: Double,
        high: Double,
        lower: Double,
        upper: Double,
        span: Double,
        limit: Double,
        binCount: Int?,
    ) -> [Double] {
        guard high != low.nextUp, !(low == high && binCount == nil) else { return [] }
        if let binCount {
            let unit = NumberBins<Double>(range: 0...1, count: max(1, binCount))
            return unit.thresholds.dropFirst().dropLast().compactMap { fraction in
                let threshold = span.isFinite ? lower.addingProduct(span, fraction) : (lower * (1 - fraction)).addingProduct(upper, fraction)
                return threshold > lower && threshold < upper ? threshold : nil
            }
        }
        let magnitude = max(abs(low), abs(high))
        let resolution = max(low.ulp, high.ulp)
        let sampleCount = Double(finite.count)
        let nominalWidth = span / sampleCount
        if nominalWidth > max(resolution, Double.leastNormalMagnitude.squareRoot()),
            magnitude < (limit / (4 * sampleCount)).squareRoot()
        {
            return NumberBins(data: finite, minimumStride: resolution).thresholds
        }
        let origin = span.isFinite ? low : 0
        let scale = span.isFinite ? span : magnitude
        let values = finite.map { value in (value - origin) / scale }
        let normalized = NumberBins(data: values, minimumStride: resolution / scale)
        return normalized.thresholds.map { value in min(limit, max(-limit, origin.addingProduct(value, scale))) }
    }
}

public struct ActivityDay: Equatable, Sendable {
    public let date: Date
    public let level: Int
    public let accessibilityLabel: String?

    public init(_ date: Date, level: Int, accessibilityLabel: String? = nil) {
        self.date = date
        self.level = level
        self.accessibilityLabel = accessibilityLabel
    }
}

package struct ActivityCell {
    static let fillRatio = 0.84

    let week: Double
    let weekday: Int
    let color: Color
    let label: Text
    let value: Text
    var start: Double { week + (1 - Self.fillRatio) / 2 }
    var end: Double { week + (1 + Self.fillRatio) / 2 }
}

public struct ActivityCalendar: Equatable, Sendable {
    public let calendar: Calendar
    public let days: Range<Date>
    public let weekCount: Int
    private let firstWeekCenter: Date

    public init?(_ range: ClosedRange<Date>, calendar: Calendar) {
        guard range.lowerBound.timeIntervalSinceReferenceDate.isFinite,
            range.upperBound.timeIntervalSinceReferenceDate.isFinite,
            let firstDay = calendar.dateInterval(of: .day, for: range.lowerBound),
            let lastDay = calendar.dateInterval(of: .day, for: range.upperBound),
            let firstWeek = calendar.dateInterval(of: .weekOfYear, for: firstDay.start),
            let lastWeek = calendar.dateInterval(of: .weekOfYear, for: lastDay.start)
        else { return nil }
        let lastWeekCenter = lastWeek.start.addingTimeInterval(lastWeek.duration / 2)
        guard let offset = calendar.dateComponents([.weekOfYear], from: firstWeek.start, to: lastWeekCenter).weekOfYear,
            offset >= 0, lastDay.end > firstDay.start
        else { return nil }
        self.calendar = calendar
        days = firstDay.start..<lastDay.end
        firstWeekCenter = firstWeek.start.addingTimeInterval(firstWeek.duration / 2)
        weekCount = offset + 1
    }

    public func week(at index: Int) -> Range<Date>? {
        guard (0..<weekCount).contains(index),
            let center = calendar.date(byAdding: .weekOfYear, value: index, to: firstWeekCenter),
            let week = calendar.dateInterval(of: .weekOfYear, for: center)
        else { return nil }
        let start = max(days.lowerBound, week.start)
        let end = min(days.upperBound, week.end)
        return start < end ? start..<end : nil
    }
}

package struct SeriesChartModel<Position: Plottable & Sendable> where Position.PrimitivePlottable: Comparable & Hashable {
    struct Observation: Hashable {
        let position: Position.PrimitivePlottable
        let value: Double
        let series: String
        let run: Int
    }

    struct LineViewport {
        let positions: OrderedSet<Position.PrimitivePlottable>
        let ranks: [Int]
        let series: [(indices: Range<Int>, ascending: Bool?)]
        let names: [String]
        let values: ClosedRange<Double>
        let points: Set<Observation>
    }

    let observations: [Observation]
    let gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)]
    let readings: OrderedDictionary<Position.PrimitivePlottable, [Observation]>
    let categories: OrderedSet<Position.PrimitivePlottable>
    let extent: ClosedRange<Position.PrimitivePlottable>?
    let scrollDomain: (span: Double, minimumWidth: Double)?
    let points: [Observation]
    let lineViewport: LineViewport?
    let seriesCount: Int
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
        let verticalDomain = if case .horizontalBars = style { true } else { false }
        let isCategorical = verticalDomain || Self.isCategorical
        let supplied = series.lazy.flatMap(\.samples).compactMap { sample in sample.position?.primitivePlottable }
        var grouped = OrderedDictionary(grouping: built.observations, by: \.position)
        let (categories, readings): (OrderedSet<Position.PrimitivePlottable>, OrderedDictionary<Position.PrimitivePlottable, [Observation]>) =
            if isLine, isCategorical, hasMissing {
                {
                    let order = OrderedSet(supplied)
                    let ordered = OrderedDictionary(uniqueKeysWithValues: order.lazy.compactMap { position in grouped[position].map { (position, $0) } })
                    return (order, ordered)
                }()
            } else {
                {
                    if !isCategorical { grouped.sort() }
                    return (isCategorical ? OrderedSet(grouped.keys) : [], grouped)
                }()
            }
        let extent: ClosedRange<Position.PrimitivePlottable>? =
            if isLine, !isCategorical, hasMissing || spacingInPoints != nil, let (first, last) = supplied.minAndMax(), first < last {
                first...last
            } else {
                nil
            }
        let scrollDomain = Self.computeScrollDomain(spacingInPoints: spacingInPoints, categories: categories, extent: extent, keys: grouped.keys)
        let viewportArea: Bool? = if scrollDomain != nil, case .line(nil, let area, _) = style { area } else { nil }
        let extrema =
            viewportArea != nil || (showsExtrema && isLine)
            ? built.observations.minAndMax { lhs, rhs in lhs.value < rhs.value }
            : nil
        let points = Self.collectHighlightPoints(isolated: built.isolated, extrema: showsExtrema && isLine ? extrema : nil)

        self.observations = built.observations
        self.gaps = built.gaps
        self.readings = readings
        self.categories = categories
        self.extent = extent
        self.scrollDomain = scrollDomain
        self.points = points
        self.seriesCount = built.seriesRanges.count
        self.verticalDomain = verticalDomain
        self.lineViewport = Self.makeLineViewport(
            area: viewportArea,
            extrema: extrema,
            categories: categories,
            readings: readings,
            observations: built.observations,
            seriesRanges: built.seriesRanges,
            baseline: baseline,
            points: points,
        )
    }

    static func distance(from start: Position.PrimitivePlottable, to end: Position.PrimitivePlottable) -> Double? {
        switch (start, end) {
            case (let start as Date, let end as Date): end.timeIntervalSince(start)
            case (let start as any BinaryFloatingPoint, let end as any BinaryFloatingPoint): Double(end) - Double(start)
            case (let start as any BinaryInteger, let end as any BinaryInteger):
                if let lower = Int128(exactly: start), let upper = Int128(exactly: end) { Double(upper - lower) } else { nil }
            default: nil
        }
    }

    private static func buildRuns(
        _ series: [ChartSeries<Position>],
        isLine: Bool,
    ) -> (observations: [Observation], isolated: [Observation], gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)], seriesRanges: [Range<Int>]) {
        let initial = (
            observations: [Observation](),
            isolated: [Observation](),
            gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)](),
            seriesRanges: [Range<Int>](),
            usedLabels: Set(series.lazy.map(\.name)),
            nextSuffix: [String: Int](),
        )
        let built = series.reduce(into: initial) { state, item in
            let runs = item.samples.split { sample in sample.value == nil }
            guard !runs.isEmpty else { return }
            let label = uniqueSeriesLabel(item.name, usedLabels: &state.usedLabels, nextSuffix: &state.nextSuffix)
            let start = state.observations.count
            var previous: Observation?
            for samples in runs {
                let run = state.observations.count
                let runPoints = samples.compactMap { sample -> Observation? in
                    guard let position = sample.position, let value = sample.value else { return nil }
                    return Observation(position: position.primitivePlottable, value: value, series: label, run: run)
                }
                state.observations.append(contentsOf: runPoints)
                if isLine, let first = runPoints.first {
                    if let previous {
                        state.gaps.append((previous.position, previous.value, run))
                        state.gaps.append((first.position, first.value, run))
                    }
                    if runPoints.count == 1 { state.isolated.append(first) }
                    previous = runPoints.last
                }
            }
            state.seriesRanges.append(start..<state.observations.count)
        }
        return (built.observations, built.isolated, built.gaps, built.seriesRanges)
    }

    private static func computeScrollDomain(
        spacingInPoints: CGFloat?,
        categories: OrderedSet<Position.PrimitivePlottable>,
        extent: ClosedRange<Position.PrimitivePlottable>?,
        keys: OrderedSet<Position.PrimitivePlottable>,
    ) -> (span: Double, minimumWidth: Double)? {
        spacingInPoints.flatMap { points -> (span: Double, minimumWidth: Double)? in
            if categories.count > 1 {
                let span = Double(categories.count)
                let width = span * Double(points)
                return width.isFinite ? (span, width) : nil
            }
            guard let extent, let span = distance(from: extent.lowerBound, to: extent.upperBound),
                let interval = keys.adjacentPairs().lazy.compactMap({ first, second in distance(from: first, to: second) }).min(),
                interval > 0
            else { return nil }
            let width = (span / interval) * Double(points)
            return width.isFinite ? (span, width) : nil
        }
    }

    private static func collectHighlightPoints(
        isolated: [Observation],
        extrema: (min: Observation, max: Observation)?,
    ) -> [Observation] {
        guard let extrema else { return isolated }
        let endpoints: [Observation] = extrema.min.value == extrema.max.value ? [extrema.min] : [extrema.min, extrema.max]
        let markedRuns = Set(isolated.lazy.map(\.run))
        return isolated + endpoints.filter { point in !markedRuns.contains(point.run) }
    }

    private static func makeLineViewport(
        area: Bool?,
        extrema: (min: Observation, max: Observation)?,
        categories: OrderedSet<Position.PrimitivePlottable>,
        readings: OrderedDictionary<Position.PrimitivePlottable, [Observation]>,
        observations: [Observation],
        seriesRanges: [Range<Int>],
        baseline: Double?,
        points: [Observation],
    ) -> LineViewport? {
        guard let area, let extrema else { return nil }
        let positions = categories.isEmpty ? readings.keys : categories
        let ranks = observations.compactMap { observation in positions.firstIndex(of: observation.position) }
        let orderedSeries = seriesRanges.map { indices -> (Range<Int>, Bool?) in
            let neighbors = ranks[indices].adjacentPairs()
            let ascending: Bool? =
                if neighbors.allSatisfy({ previous, next in previous <= next }) {
                    true
                } else if neighbors.allSatisfy({ previous, next in previous >= next }) {
                    false
                } else {
                    nil
                }
            return (indices, ascending)
        }
        let validBaseline = baseline.flatMap { value in value.isFinite ? value : nil }
        let lower = min(extrema.min.value, validBaseline ?? extrema.min.value)
        let upper = max(extrema.max.value, validBaseline ?? extrema.max.value)
        return LineViewport(
            positions: positions,
            ranks: ranks,
            series: orderedSeries,
            names: seriesRanges.map { indices in observations[indices.lowerBound].series },
            values: area ? min(0, lower)...max(0, upper) : lower...upper,
            points: Set(points),
        )
    }

    private static func uniqueSeriesLabel(_ name: String, usedLabels: inout Set<String>, nextSuffix: inout [String: Int]) -> String {
        guard let start = nextSuffix[name] else {
            nextSuffix[name] = 2
            usedLabels.insert(name)
            return name
        }
        let chosen =
            sequence(first: start) { current in current + 1 }
            .first { suffix in !usedLabels.contains("\(name) (\(suffix))") } ?? start
        let unique = "\(name) (\(chosen))"
        usedLabels.insert(unique)
        nextSuffix[name] = chosen + 1
        return unique
    }
}

internal struct ChartPlotFrames: Equatable {
    let plot: CGRect
    let container: CGRect
}

// --- [COMPOSITION] ---------------------------------------------------------------------

internal struct ChartInspectionCallout<Body: View>: View {
    @Environment(\.theme) private var theme
    let heading: Text
    let content: Body

    init(heading: Text, @ViewBuilder content: () -> Body) {
        self.heading = heading
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
        VStack(alignment: .leading, spacing: theme.spacing.xs) {
            heading
                .fontWeight(.semibold)
                .foregroundStyle(theme.colors.primary)
            content
                .foregroundStyle(theme.colors.secondary)
        }
        .font(.caption.monospacedDigit())
        .padding(theme.spacing.sm)
        .surface(.panel, in: shape)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

internal struct ChartPlotHoverOverlay: View {
    let proxy: ChartProxy
    let frames: ChartPlotFrames?
    let isInteractive: Bool
    let onFramesChange: (ChartPlotFrames?) -> Void
    let onHover: (HoverPhase, ChartPlotFrames) -> Void

    var body: some View {
        let containerSize = frames?.container.size ?? .zero
        Color.clear
            .contentShape(Rectangle())
            .frame(width: max(0, containerSize.width), height: max(0, containerSize.height))
            .onContinuousHover { phase in
                if let frames {
                    onHover(phase, frames)
                }
            }
            .onGeometryChange(for: ChartPlotFrames?.self) { [plotAnchor = proxy.plotFrame, containerAnchor = proxy.plotContainerFrame] geometry in
                plotAnchor.map { anchor in
                    ChartPlotFrames(
                        plot: geometry[anchor],
                        container: geometry[containerAnchor ?? anchor],
                    )
                }
            } action: { updated in
                onFramesChange(updated)
            }
            .position(x: frames?.container.midX ?? 0, y: frames?.container.midY ?? 0)
            .allowsHitTesting(isInteractive)
            .accessibilityHidden(true)
    }
}
