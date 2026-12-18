internal import Accessibility
internal import Algorithms
public import Charts
public import Foundation
internal import Interface
internal import Observation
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

extension ChartSeriesStyle.Symbol {
    internal var shape: BasicChartSymbolShape {
        switch self {
        case .circle: .circle
        case .square: .square
        case .diamond: .diamond
        case .triangle: .triangle
        case .cross: .cross
        case .plus: .plus
        }
    }
}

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

struct HistogramModel: Equatable, Sendable {
    let bins: [HistogramBin]
    let totalSamples: Int
    let excludedSamples: Int
    let domain: ClosedRange<Double>?
    let maximumCount: Int

    init(_ samples: [Double], binCount: Int? = nil) {
        let computed = HistogramBin.counts(samples, binCount: binCount)
        bins = computed
        totalSamples = computed.reduce(0) { sum, bin in sum + bin.count }
        excludedSamples = max(0, samples.count - totalSamples)
        domain = computed.first.flatMap { first in computed.last.map { last in first.lowerBound...last.upperBound } }
        maximumCount = computed.map(\.count).max() ?? 0
    }

    func binIndex(containing value: Double) -> Int? {
        switch value.isFinite {
        case false: return nil
        case true:
            let index = bins.partitioningIndex { bin in bin.upperBound > value }
            return switch (bins.indices.contains(index), bins.last) {
            case (true, _) where value >= bins[index].lowerBound: index
            case (false, let last?) where value == last.upperBound: bins.endIndex - 1
            default: nil
            }
        }
    }

    func probe(value: Double) -> ChartProbeOutcome<ClosedRange<Double>, HistogramBin> {
        switch binIndex(containing: value) {
        case let index?:
            let bin = bins[index]
            return bin.count > 0 ? .hit(position: bin.range, value: bin) : .missing(position: bin.range)
        case nil: return .outOfRange
        }
    }

    func rangeLabel(for bin: HistogramBin, locale: Locale) -> String {
        "\(bin.lowerBound.formatted(.number.locale(locale)))–\(bin.upperBound.formatted(.number.locale(locale)))"
    }

    func accessibilityProjection(locale: Locale, layoutDirection: LayoutDirection) -> ChartAccessibilityProjection {
        var valueTitle = LocalizedStringResource("Value", bundle: .module)
        valueTitle.locale = locale
        var countTitle = LocalizedStringResource("Count", bundle: .module)
        countTitle.locale = locale
        var titleResource = LocalizedStringResource("Histogram", bundle: .module)
        titleResource.locale = locale
        let categories = bins.map { rangeLabel(for: $0, locale: locale) }
        let points = zip(bins, categories).map { bin, label in ChartAccessibilityProjection.Point(x: .category(label), y: Double(bin.count), label: label) }
        return ChartAccessibilityProjection(
            title: String(localized: titleResource), xAxis: .categorical(title: String(localized: valueTitle), categories: categories),
            yAxisTitle: String(localized: countTitle), yRange: 0...Double(max(1, maximumCount)),
            series: [ChartAccessibilityProjection.Series(name: String(localized: countTitle), isContinuous: false, points: points)], locale: locale,
            layoutDirection: layoutDirection)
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

struct ActivityCell: Equatable, Sendable {
    let date: Date
    let week: Double
    let weekday: Int
    let level: Int
    let hasSample: Bool
    let color: Color
    let labelText: String
    let valueText: String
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

    func date(atWeek index: Int, weekday: Int) -> Date? {
        week(at: index).flatMap { range in
            let weekDates = sequence(first: range.lowerBound) { date -> Date? in
                calendar.dateInterval(of: .day, for: date).map(\.end).flatMap { end in end > date && range.contains(end) ? end : nil }
            }
            return weekDates.first { date in calendar.component(.weekday, from: date) == weekday }
        }
    }

    func allDates() -> [Date] {
        Array(
            sequence(first: days.lowerBound) { date -> Date? in
                calendar.dateInterval(of: .day, for: date).map(\.end).flatMap { end in end > date && days.contains(end) ? end : nil }
            })
    }
}

struct ActivityHeatmapModel: Equatable, Sendable {
    let dates: ActivityCalendar
    let daysByDate: [Date: ActivityDay]
    let weekdayOrder: [Int]
    let maxLevel: Int

    init?(days: [ActivityDay], range: ClosedRange<Date>, calendar: Calendar) {
        switch ActivityCalendar(range, calendar: calendar) {
        case nil: return nil
        case let dates?:
            self.dates = dates
            let normalized = days.lazy.filter(\.date.timeIntervalSinceReferenceDate.isFinite).map { day in (calendar.startOfDay(for: day.date), day) }
            let map = Dictionary(normalized, uniquingKeysWith: { _, latest in latest })
            daysByDate = map
            let weekdayCount = max(1, calendar.shortStandaloneWeekdaySymbols.count)
            weekdayOrder = (0..<weekdayCount).map { index in (index + calendar.firstWeekday - 1) % weekdayCount + 1 }
            maxLevel = map.values.map(\.level).max() ?? 0
        }
    }

    func probe(date: Date) -> ChartProbeOutcome<Date, ActivityDay> {
        let day = dates.calendar.startOfDay(for: date)
        return switch (dates.days.contains(day), daysByDate[day]) {
        case (false, _): .outOfRange
        case (true, let entry?): .hit(position: day, value: entry)
        case (true, nil): .missing(position: day)
        }
    }

    func probe(week: Double, weekday: Int) -> ChartProbeOutcome<Date, ActivityDay> {
        switch week.isFinite ? Int(exactly: week.rounded(.down)) : nil {
        case let index?: dates.date(atWeek: index, weekday: weekday).map(probe(date:)) ?? .outOfRange
        case nil: .outOfRange
        }
    }

    func label(for date: Date, locale: Locale) -> String {
        let day = dates.calendar.startOfDay(for: date)
        switch daysByDate[day]?.accessibilityLabel {
        case var custom?:
            custom.locale = locale
            return String(localized: custom)
        case nil:
            let style = Date.FormatStyle(locale: dates.calendar.locale ?? locale, calendar: dates.calendar, timeZone: dates.calendar.timeZone).month().day().year()
            return day.formatted(style)
        }
    }

    func valueLabel(for outcome: ChartProbeOutcome<Date, ActivityDay>, locale: Locale) -> String {
        switch outcome {
        case .hit(_, let entry): return entry.level.formatted(.number.locale(locale))
        case .missing:
            var missing = LocalizedStringResource("No Activity", bundle: .module)
            missing.locale = locale
            return String(localized: missing)
        case .outOfRange: return ""
        }
    }

    func visibleProjection(
        weeks: ClosedRange<Int>, colors: [Color], fillRatio: Double, locale: Locale
    ) -> (cells: [ActivityCell], months: OrderedDictionary<Double, Date>) {
        let calendar = dates.calendar
        func monthStart(for week: Range<Date>?) -> Date? { week.flatMap { range in calendar.dateInterval(of: .month, for: range.lowerBound)?.start } }
        let weekRanges = weeks.map { index in (index: index, range: dates.week(at: index)) }
        let priorWeek = (index: weeks.lowerBound - 1, range: dates.week(at: weeks.lowerBound - 1))
        let monthEntries = chain(CollectionOfOne(priorWeek), weekRanges).adjacentPairs().compactMap { previous, current -> (Double, Date)? in
            current.range.flatMap { week in monthStart(for: week) != monthStart(for: previous.range) ? (Double(current.index) + 0.5, week.lowerBound) : nil }
        }
        let cells = weekRanges.flatMap { entry -> [ActivityCell] in
            entry.range.map { week in
                let weekDates = sequence(first: week.lowerBound) { (date: Date) -> Date? in
                    calendar.dateInterval(of: .day, for: date).map(\.end).flatMap { end in end > date && week.contains(end) ? end : nil }
                }
                return weekDates.map { date in
                    let input = daysByDate[date]
                    let value = input?.level ?? 0
                    let level = min(max(0, colors.count - 1), max(0, value))
                    let outcome: ChartProbeOutcome<Date, ActivityDay> = input.map { .hit(position: date, value: $0) } ?? .missing(position: date)
                    return ActivityCell(
                        date: date, week: Double(entry.index), weekday: calendar.component(.weekday, from: date), level: value, hasSample: input != nil,
                        color: colors.isEmpty ? .clear : colors[level], labelText: label(for: date, locale: locale), valueText: valueLabel(for: outcome, locale: locale), fillRatio: fillRatio)
                }
            } ?? []
        }
        return (cells, OrderedDictionary(uniqueKeysWithValues: monthEntries))
    }

    func accessibilityProjection(locale: Locale, layoutDirection: LayoutDirection) -> ChartAccessibilityProjection {
        var titleResource = LocalizedStringResource("Activity Heatmap", bundle: .module)
        titleResource.locale = locale
        var dateTitle = LocalizedStringResource("Date", bundle: .module)
        dateTitle.locale = locale
        var levelTitle = LocalizedStringResource("Activity Level", bundle: .module)
        levelTitle.locale = locale
        let allDays = dates.allDates()
        let categories = allDays.map { label(for: $0, locale: locale) }
        let points = zip(allDays, categories).map { date, title -> ChartAccessibilityProjection.Point in
            let level = daysByDate[date].map { Double($0.level) }
            return ChartAccessibilityProjection.Point(x: .category(title), y: level, label: title)
        }
        return ChartAccessibilityProjection(
            title: String(localized: titleResource), xAxis: .categorical(title: String(localized: dateTitle), categories: categories),
            yAxisTitle: String(localized: levelTitle), yRange: 0...Double(max(1, maxLevel)),
            series: [ChartAccessibilityProjection.Series(name: String(localized: levelTitle), isContinuous: false, points: points)], locale: locale,
            layoutDirection: layoutDirection)
    }
}

struct ChartAccessibilityProjection: Sendable {
    enum XAxis: Sendable {
        case numeric(title: String, range: ClosedRange<Double>, format: @Sendable (Double) -> String)
        case categorical(title: String, categories: [String])
    }

    enum XValue: Sendable {
        case numeric(Double)
        case category(String)
    }

    struct Point: Sendable {
        let x: XValue
        let y: Double?
        let label: String?
    }

    struct Series: Sendable {
        let name: String
        let isContinuous: Bool
        let points: [Point]
    }

    let title: String
    let xAxis: XAxis
    let yAxisTitle: String
    let yRange: ClosedRange<Double>
    let series: [Series]
    let locale: Locale
    let layoutDirection: LayoutDirection

    func makeChartDescriptor() -> AXChartDescriptor {
        let validLower = yRange.lowerBound.isFinite ? yRange.lowerBound : 0
        let validUpper = yRange.upperBound.isFinite ? max(validLower, yRange.upperBound) : max(validLower, 1)
        let effectiveRange = validLower == validUpper ? validLower...(validLower + 1) : validLower...validUpper
        let yAxis = AXNumericDataAxisDescriptor(title: yAxisTitle, range: effectiveRange, gridlinePositions: []) { [locale] value in
            value.formatted(.number.locale(locale))
        }
        let resolvedXAxis: any AXDataAxisDescriptor =
            switch xAxis {
            case .numeric(let axisTitle, let range, let format):
                {
                    let low = range.lowerBound.isFinite ? range.lowerBound : 0
                    let high = range.upperBound.isFinite ? max(low, range.upperBound) : max(low, 1)
                    let axisRange = low == high ? low...(low + 1) : low...high
                    return AXNumericDataAxisDescriptor(title: axisTitle, range: axisRange, gridlinePositions: [], valueDescriptionProvider: format)
                }()
            case .categorical(let axisTitle, let categories):
                AXCategoricalDataAxisDescriptor(title: axisTitle, categoryOrder: categories)
            }
        let descriptors = series.map { entry in
            AXDataSeriesDescriptor(
                name: entry.name, isContinuous: entry.isContinuous,
                dataPoints: entry.points.map { point in
                    switch point.x {
                    case .numeric(let x): AXDataPoint(x: x, y: point.y, label: point.label)
                    case .category(let category): AXDataPoint(x: category, y: point.y, label: point.label)
                    }
                })
        }
        let descriptor = AXChartDescriptor(title: title, summary: nil, xAxis: resolvedXAxis, yAxis: yAxis, additionalAxes: [], series: descriptors)
        descriptor.contentDirection = layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        return descriptor
    }
}

struct ChartAccessibilityDescriptorBridge: AXChartDescriptorRepresentable {
    let projection: ChartAccessibilityProjection

    func makeChartDescriptor() -> AXChartDescriptor { projection.makeChartDescriptor() }

    func updateChartDescriptor(_ descriptor: AXChartDescriptor) {
        let next = makeChartDescriptor()
        descriptor.title = next.title
        descriptor.xAxis = next.xAxis
        descriptor.yAxis = next.yAxis
        descriptor.series = next.series
        descriptor.contentDirection = next.contentDirection
    }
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
            case .bars(let axis, _): axis == .horizontal
            case .line: false
            }
        let isCategorical = verticalDomain || Self.isCategorical
        let supplied = Array(series.lazy.flatMap(\.samples).compactMap { sample in sample.position?.primitivePlottable })
        let grouped = OrderedDictionary(grouping: built.observations, by: \.position)
        let categories = isCategorical ? OrderedSet(isLine && hasMissing ? supplied : grouped.keys.elements) : []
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

    var navigationPositions: OrderedSet<Position.PrimitivePlottable> { allPositions.isEmpty ? OrderedSet(readings.keys) : allPositions }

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
            switch inRange {
            case false: return .outOfRange
            case true:
                let nearestAll = nearest(in: navigationPositions, partitioningAt: { $0 >= position }, distance: { candidate in Self.distance(from: position, to: candidate).map(abs) })
                return switch nearestAll {
                case let matched? where readings[matched] != nil: .hit(position: matched, value: readings[matched] ?? [])
                case let matched?: .missing(position: matched)
                case nil: .outOfRange
                }
            }
        }
    }

    func nearest<Distance: Comparable>(partitioningAt boundary: (Position.PrimitivePlottable) -> Bool, distance: (Position.PrimitivePlottable) -> Distance?) -> Position.PrimitivePlottable? {
        nearest(in: readings.keys, partitioningAt: boundary, distance: distance)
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
        positionTitle: LocalizedStringResource, valueTitle: LocalizedStringResource, locale: Locale, valueGuides: [Double], layoutDirection: LayoutDirection, isContinuous: Bool
    ) -> ChartAccessibilityProjection {
        var resolvedPos = positionTitle
        resolvedPos.locale = locale
        var resolvedVal = valueTitle
        resolvedVal.locale = locale
        let posName = String(localized: resolvedPos)
        let valName = String(localized: resolvedVal)
        let baseRange = valueRange ?? 0...1
        let lower = min(baseRange.lowerBound, valueGuides.min() ?? baseRange.lowerBound)
        let upper = max(baseRange.upperBound, valueGuides.max() ?? baseRange.upperBound)
        let positions = navigationPositions
        let xAxis: ChartAccessibilityProjection.XAxis
        let seriesDescriptors: [ChartAccessibilityProjection.Series]
        switch (categories.isEmpty, positions.first, positions.last) {
        case (true, let start?, let end?) where Self.distance(from: start, to: end)?.isFinite == true:
            let length = Self.distance(from: start, to: end) ?? 0
            let format: @Sendable (Double) -> String
            switch start {
            case let date as Date:
                let style = Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale)
                format = { offset in date.addingTimeInterval(offset).formatted(style) }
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
            seriesDescriptors = labels.map { seriesID, name in
                let byPos = Dictionary(observations.filter { $0.series == seriesID }.map { ($0.position, $0.value) }, uniquingKeysWith: { _, latest in latest })
                let points: [ChartAccessibilityProjection.Point] = positions.compactMap { position in
                    Self.distance(from: start, to: position).map { dx in
                        ChartAccessibilityProjection.Point(x: .numeric(dx), y: byPos[position], label: String(describing: position))
                    }
                }
                return ChartAccessibilityProjection.Series(name: name, isContinuous: isContinuous && points.count > 1, points: points)
            }
        default:
            let categoryLabels = positions.map { String(describing: $0) }
            xAxis = .categorical(title: posName, categories: categoryLabels)
            seriesDescriptors = labels.map { seriesID, name in
                let byPos = Dictionary(observations.filter { $0.series == seriesID }.map { ($0.position, $0.value) }, uniquingKeysWith: { _, latest in latest })
                let points = positions.map { position in
                    ChartAccessibilityProjection.Point(x: .category(String(describing: position)), y: byPos[position], label: String(describing: position))
                }
                return ChartAccessibilityProjection.Series(name: name, isContinuous: isContinuous && points.count > 1, points: points)
            }
        }
        return ChartAccessibilityProjection(
            title: posName, xAxis: xAxis, yAxisTitle: valName, yRange: lower...upper, series: seriesDescriptors, locale: locale, layoutDirection: layoutDirection)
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
    ) -> (
        observations: [Observation], isolated: [Observation], gaps: [(position: Position.PrimitivePlottable, value: Double, run: Int)], seriesRanges: [Range<Int>],
        seriesStyles: OrderedDictionary<Int, ChartSeriesStyle>
    ) {
        let reserved = Dictionary(series.enumerated().compactMap { index, item in item.id.map { ($0, index) } }, uniquingKeysWith: { first, _ in first })
        let available = (0...).lazy.filter { reserved[$0] == nil }
        let populated = zip(series.enumerated(), available).compactMap {
            entry, fallback -> (id: Int, name: String, style: ChartSeriesStyle?, runs: [ArraySlice<ChartSeries<Position>.Sample>])? in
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

struct ChartInspectionRuleOverlay<Callout: View>: View {
    @Environment(\.theme) private var theme
    let axis: Axis
    let plotCoordinate: CGFloat?
    let frames: ChartPlotFrames?
    let callout: () -> Callout

    var body: some View {
        switch (plotCoordinate, frames) {
        case (let coord?, let frames?) where coord.isFinite && frames.container.width > 0 && frames.container.height > 0:
            let containerCoord =
                axis == .horizontal ? (coord + frames.plot.minX - frames.container.minX) : (coord + frames.plot.minY - frames.container.minY)
            let inBounds = axis == .horizontal ? (0...frames.container.width).contains(containerCoord) : (0...frames.container.height).contains(containerCoord)
            switch inBounds {
            case false: EmptyView()
            case true:
                let lineX = frames.container.minX + containerCoord
                let lineY = frames.container.minY + containerCoord
                ZStack(alignment: .topLeading) {
                    switch axis {
                    case .horizontal:
                        Rectangle().fill(theme.colors.secondary).frame(width: 1, height: frames.container.height)
                            .position(x: lineX, y: frames.container.midY)
                        callout().fixedSize().position(
                            x: min(max(frames.container.minX + 72, lineX), frames.container.maxX - 72),
                            y: max(frames.container.minY + 24, frames.container.minY + 28))
                    case .vertical:
                        Rectangle().fill(theme.colors.secondary).frame(width: frames.container.width, height: 1)
                            .position(x: frames.container.midX, y: lineY)
                        callout().fixedSize().position(
                            x: max(frames.container.minX + 72, frames.container.maxX - 80),
                            y: min(max(frames.container.minY + 24, lineY), frames.container.maxY - 24))
                    }
                }.allowsHitTesting(false).accessibilityHidden(true)
            }
        default: EmptyView()
        }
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

struct ChartAppearance<Series: Plottable & Hashable>: ViewModifier {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.pixelLength) private var pixelLength

    let series: [Series]
    let overrides: [Series: Color]
    let showsAxes: Bool
    var labels: OrderedDictionary<Series, String>?
    var xLabel: (@MainActor (AxisValue) -> Text?)?
    var yLabel: (@MainActor (AxisValue) -> Text?)?

    private var colors: [Color] {
        let palette = theme.colors.chartSeries
        return (palette.isEmpty ? [theme.colors.accent] : palette).map { color in color.color(for: colorScheme, contrast: contrast).swiftUIColor }
    }

    func body(content: Content) -> some View {
        let palette = colors
        let axisStroke = showsAxes ? StrokeStyle(lineWidth: hairlineStrokeWidth(pixelLength: pixelLength, contrast: contrast, multiplier: chartStyle.axisLineWidthMultiplier)) : nil
        let range = zip(series, palette.cycled()).map { id, color in overrides[id] ?? color }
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

    private func legend(_ labels: OrderedDictionary<Series, String>, colors: [Color]) -> some View {
        let indicatorSize = chartStyle.legendIndicatorSize ?? theme.spacing.xs
        return ForEach(Array(zip(series, colors)), id: \.0) { id, color in
            HStack(spacing: theme.spacing.xxs) {
                Circle().fill(color).frame(width: indicatorSize, height: indicatorSize).accessibilityHidden(true)
                labels[id].map { Text(verbatim: $0).font(theme.typography.caption) }
            }
        }
    }

    @ViewBuilder private func styled(_ content: Content, colors: [Color], range: [Color]) -> some View {
        switch series {
        case []: content.chartForegroundStyleScale(range: colors).foregroundStyle(colors[0])
        default: content.chartForegroundStyleScale(domain: series, range: range, type: .category).foregroundStyle(colors[0])
        }
    }
}

extension View {
    public func chartAppearance<Series: Plottable & Hashable>(series: [Series], colors: [Series: Color] = [:], showsAxes: Bool = true) -> some View {
        modifier(ChartAppearance(series: Array(series.uniqued()), overrides: colors, showsAxes: showsAxes))
    }
}
