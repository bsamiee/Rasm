internal import Algorithms
public import Charts
public import Foundation
public import OrderedCollections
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

    public var range: ChartBinRange<Double> {
        ChartBinRange(range: lowerBound..<upperBound)
    }

    public static func counts(_ samples: [Double], binCount: Int? = nil) -> [Self] {
        let finite = samples.filter(\.isFinite)
        guard let (low, high) = finite.minAndMax() else { return [] }
        let limit = Double.greatestFiniteMagnitude
        let padding = low == high ? max(0.5, abs(low) * 0.05) : 0
        let lower = max(-limit, low - padding)
        let upper = min(limit, high + padding)
        let span = upper - lower
        let candidates: [Double]
        if high == low.nextUp || (low == high && binCount == nil) {
            candidates = []
        } else if let binCount {
            let unit = NumberBins<Double>(range: 0...1, count: max(1, binCount))
            candidates = unit.thresholds.dropFirst().dropLast().compactMap { fraction in
                let threshold =
                    if span.isFinite {
                        lower.addingProduct(span, fraction)
                    } else {
                        (lower * (1 - fraction)).addingProduct(upper, fraction)
                    }
                return threshold > lower && threshold < upper ? threshold : nil
            }
        } else {
            let magnitude = max(abs(low), abs(high))
            let resolution = max(low.ulp, high.ulp)
            let sampleCount = Double(finite.count)
            let nominalWidth = span / sampleCount
            if nominalWidth > max(resolution, Double.leastNormalMagnitude.squareRoot()),
                magnitude < (limit / (4 * sampleCount)).squareRoot()
            {
                candidates = NumberBins(data: finite, minimumStride: resolution).thresholds
            } else {
                let origin = span.isFinite ? low : 0
                let scale = span.isFinite ? span : magnitude
                let values = finite.map { value in (value - origin) / scale }
                let normalized = NumberBins(data: values, minimumStride: resolution / scale)
                candidates = normalized.thresholds.map { value in min(limit, max(-limit, origin.addingProduct(value, scale))) }
            }
        }
        let start = min(lower, candidates.first ?? lower)
        let thresholds = chain(candidates, CollectionOfOne(upper)).reduce(into: [start]) { thresholds, candidate in
            if candidate > (thresholds.last ?? start) { thresholds.append(candidate) }
        }
        let ranges = NumberBins(thresholds: thresholds)
        let last = ranges.endIndex - 1
        let counts = finite.reduce(into: Array(repeating: 0, count: ranges.count)) { counts, sample in
            let index = min(last, max(ranges.startIndex, ranges.index(for: sample)))
            counts[index - ranges.startIndex] += 1
        }
        return zip(ranges, counts).map { range, count in
            Self(lowerBound: range.lowerBound, upperBound: range.upperBound, count: count)
        }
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
    typealias Domain = Position.PrimitivePlottable

    struct Observation: Hashable {
        let position: Domain
        let value: Double
        let series: String
        let run: Int
    }

    typealias Gap = (position: Domain, value: Double, run: Int)

    struct LineViewport {
        let positions: OrderedSet<Domain>
        let ranks: [Int]
        let series: [(indices: Range<Int>, ascending: Bool?)]
        let names: [String]
        let values: ClosedRange<Double>
        let points: Set<Observation>
    }

    let observations: [Observation]
    let gaps: [Gap]
    let readings: OrderedDictionary<Domain, [Observation]>
    let categories: OrderedSet<Domain>
    let extent: ClosedRange<Domain>?
    let scrollDomain: (span: Double, minimumWidth: Double)?
    let points: [Observation]
    let lineViewport: LineViewport?
    let verticalDomain: Bool
    static var isCategorical: Bool { Domain.self == String.self }

    init(_ series: [ChartSeries<Position>], style: SeriesPlotStyle, baseline: Double?, showsExtrema: Bool) {
        let names = Set(series.lazy.map(\.name))
        let (isLine, spacingInPoints): (Bool, CGFloat?) =
            switch style {
                case .line(_, _, let spacing): (true, spacing.flatMap { value in value.isFinite && value > 0 ? value : nil })
                default: (false, nil)
            }
        let initial = (
            observations: [Observation](),
            isolated: [Observation](),
            gaps: [Gap](),
            seriesRanges: [Range<Int>](),
            nextSuffix: [String: Int](),
            hasMissing: false,
        )
        let built = series.reduce(into: initial) { state, item in
            let runs = item.samples.split { sample in
                state.hasMissing = state.hasMissing || (sample.position != nil && sample.value == nil)
                return sample.value == nil
            }
            guard !runs.isEmpty else { return }
            let label = Self.uniqueSeriesLabel(item.name, reserved: names, nextSuffix: &state.nextSuffix)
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
        let observations = built.observations
        var isolated = built.isolated
        let gaps = built.gaps
        let seriesRanges = built.seriesRanges
        let hasMissing = built.hasMissing
        let verticalDomain = if case .horizontalBars = style { true } else { false }
        let isCategorical = verticalDomain || Self.isCategorical
        let supplied = series.lazy.flatMap(\.samples).compactMap { sample in sample.position?.primitivePlottable }
        var grouped = OrderedDictionary(grouping: observations, by: \.position)
        let categories: OrderedSet<Domain>
        if isLine, isCategorical, hasMissing {
            let order = OrderedSet(supplied)
            categories = order
            readings = OrderedDictionary(uniqueKeysWithValues: order.lazy.compactMap { position in grouped[position].map { (position, $0) } })
        } else {
            if !isCategorical { grouped.sort() }
            categories = isCategorical ? OrderedSet(grouped.keys) : []
            readings = grouped
        }
        let extent: ClosedRange<Domain>? =
            if isLine, !isCategorical, hasMissing || spacingInPoints != nil, let (first, last) = supplied.minAndMax(), first < last {
                first...last
            } else {
                nil
            }
        self.categories = categories
        self.extent = extent
        scrollDomain = spacingInPoints.flatMap { points -> (span: Double, minimumWidth: Double)? in
            if categories.count > 1 {
                let span = Double(categories.count)
                let width = span * Double(points)
                return width.isFinite ? (span, width) : nil
            }
            guard let extent, let span = Self.distance(from: extent.lowerBound, to: extent.upperBound),
                let interval = zip(grouped.keys, grouped.keys.dropFirst()).lazy.compactMap({ first, second in
                    Self.distance(from: first, to: second)
                }).min(), interval > 0
            else { return nil }
            let width = (span / interval) * Double(points)
            return width.isFinite ? (span, width) : nil
        }
        self.observations = observations
        self.gaps = gaps
        self.verticalDomain = verticalDomain
        let viewportArea: Bool? = if scrollDomain != nil, case .line(nil, let area, _) = style { area } else { nil }
        let extrema: (low: Observation, high: Observation)? = (viewportArea != nil || (showsExtrema && isLine) ? observations.first : nil).map { first in
            observations.dropFirst().reduce(into: (low: first, high: first)) { extrema, observation in
                if observation.value < extrema.low.value { extrema.low = observation }
                if observation.value > extrema.high.value { extrema.high = observation }
            }
        }
        if showsExtrema, isLine, let extrema {
            let endpoints: [Observation] = extrema.low.value == extrema.high.value ? [extrema.low] : [extrema.low, extrema.high]
            let markedRuns = Set(isolated.lazy.map(\.run))
            isolated.append(contentsOf: endpoints.filter { point in !markedRuns.contains(point.run) })
        }
        points = isolated
        if let area = viewportArea, let extrema {
            let positions = categories.isEmpty ? readings.keys : categories
            let ranks = observations.compactMap { observation in positions.firstIndex(of: observation.position) }
            let orderedSeries = seriesRanges.map { indices -> (Range<Int>, Bool?) in
                let neighbors = zip(ranks[indices], ranks[indices].dropFirst())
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
            let lower = min(extrema.low.value, validBaseline ?? extrema.low.value)
            let upper = max(extrema.high.value, validBaseline ?? extrema.high.value)
            lineViewport = LineViewport(
                positions: positions,
                ranks: ranks,
                series: orderedSeries,
                names: seriesRanges.map { indices in observations[indices.lowerBound].series },
                values: area ? min(0, lower)...max(0, upper) : lower...upper,
                points: Set(isolated),
            )
        } else {
            lineViewport = nil
        }
    }

    static func distance(from start: Domain, to end: Domain) -> Double? {
        switch (start, end) {
            case (let start as Date, let end as Date): end.timeIntervalSince(start)
            case (let start as any BinaryFloatingPoint, let end as any BinaryFloatingPoint): Double(end) - Double(start)
            case (let start as any BinaryInteger, let end as any BinaryInteger):
                if let lower = Int128(exactly: start), let upper = Int128(exactly: end) { Double(upper - lower) } else { nil }
            default: nil
        }
    }

    private static func uniqueSeriesLabel(_ name: String, reserved: Set<String>, nextSuffix: inout [String: Int]) -> String {
        guard var suffix = nextSuffix[name] else {
            nextSuffix[name] = 2
            return name
        }
        while reserved.contains("\(name) (\(suffix))") { suffix += 1 }
        nextSuffix[name] = suffix + 1
        return "\(name) (\(suffix))"
    }
}
