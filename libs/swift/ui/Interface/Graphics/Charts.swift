internal import Algorithms
public import Charts
public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

public nonisolated struct ChartSeries<Position: Plottable & Sendable>: Sendable {
    public struct Sample: Sendable {
        fileprivate let position: Position?
        fileprivate let value: Double?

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

    fileprivate let name: String
    fileprivate let samples: [Sample]

    public init(_ name: String, samples: [Sample]) {
        self.name = name
        self.samples = samples
    }
}

public nonisolated enum SeriesPlotStyle: Sendable {
    case groupedBars
    case stackedBars
    case horizontalBars(stacked: Bool = false)
    case line(interpolation: InterpolationMethod? = nil, area: Bool = false, minimumPointSpacing: CGFloat? = nil)
}

private nonisolated struct HistogramBin: Identifiable {
    let range: ChartBinRange<Double>
    let count: Int
    var id: Double { range.lowerBound }

    static func counts(_ samples: [Double], binCount: Int? = nil) -> [Self] {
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
                let values = finite.map { ($0 - origin) / scale }
                let normalized = NumberBins(data: values, minimumStride: resolution / scale)
                candidates = normalized.thresholds.map { min(limit, max(-limit, origin.addingProduct($0, scale))) }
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
        return zip(ranges, counts).map { range, count in Self(range: range, count: count) }
    }
}

public nonisolated struct ActivityDay: Sendable {
    fileprivate let date: Date
    fileprivate let level: Int
    fileprivate let accessibilityLabel: String?

    public init(_ date: Date, level: Int, accessibilityLabel: String? = nil) {
        self.date = date
        self.level = level
        self.accessibilityLabel = accessibilityLabel
    }
}

private nonisolated struct ActivityCell {
    static let fillRatio = 0.84

    let week: Double
    let weekday: Int
    let color: Color
    let label: Text
    let value: Text
    var start: Double { week + (1 - Self.fillRatio) / 2 }
    var end: Double { week + (1 + Self.fillRatio) / 2 }
}

private nonisolated struct ActivityCalendar {
    let calendar: Calendar
    let days: Range<Date>
    let weekCount: Int
    private let firstWeekCenter: Date

    init?(_ range: ClosedRange<Date>, calendar: Calendar) {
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

    func week(at index: Int) -> Range<Date>? {
        guard (0..<weekCount).contains(index),
            let center = calendar.date(byAdding: .weekOfYear, value: index, to: firstWeekCenter),
            let week = calendar.dateInterval(of: .weekOfYear, for: center)
        else { return nil }
        let start = max(days.lowerBound, week.start)
        let end = min(days.upperBound, week.end)
        return start < end ? start..<end : nil
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

private nonisolated func chartSeriesLabel(_ name: String, reserved: Set<String>, nextSuffix: inout [String: Int]) -> String {
    guard var suffix = nextSuffix[name] else {
        nextSuffix[name] = 2
        return name
    }
    while reserved.contains("\(name) (\(suffix))") { suffix += 1 }
    nextSuffix[name] = suffix + 1
    return "\(name) (\(suffix))"
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable {
    // --- [DATA]

    private typealias Domain = Position.PrimitivePlottable

    private nonisolated struct Observation: Hashable {
        let position: Domain
        let value: Double
        let series: String
        let run: Int
    }

    private typealias Gap = (position: Domain, value: Double, run: Int)

    private struct LineViewport {
        let positions: OrderedSet<Domain>
        let ranks: [Int]
        let series: [(indices: Range<Int>, ascending: Bool?)]
        let names: [String]
        let values: ClosedRange<Double>
        let points: Set<Observation>
    }

    private let observations: [Observation]
    private let gaps: [Gap]
    private let readings: OrderedDictionary<Domain, [Observation]>
    private let categories: OrderedSet<Domain>
    private let extent: ClosedRange<Domain>?
    private let style: SeriesPlotStyle
    private let scrollDomain: (span: Double, minimumWidth: Double)?
    private let positionLabel: Text
    private let valueLabel: Text
    private let seriesLabel: Text
    private let baseline: Double?
    private let showsAxes: Bool
    private let showsHover: Bool
    private let points: [Observation]
    private let lineViewport: LineViewport?
    private static var isCategorical: Bool { Domain.self == String.self }
    private let verticalDomain: Bool

    // --- [VIEWPORT]

    @State private var plotWidth: CGFloat = 0
    @State private var scrollPosition: Domain?
    @State private var visiblePositions: Range<Int>?

    private enum ProjectionFailure: Error {
        case unavailable
    }

    private var visibleLength: Double? {
        guard let scrollDomain, Double(plotWidth) < scrollDomain.minimumWidth else { return nil }
        let length = (Double(plotWidth) / scrollDomain.minimumWidth) * scrollDomain.span
        return length > 0 ? length : nil
    }

    private var visibleStart: Domain? {
        if let scrollPosition, extent?.contains(scrollPosition) ?? categories.contains(scrollPosition) { return scrollPosition }
        return extent?.lowerBound ?? categories.first
    }

    private func visiblePositions(in container: CGRect, plot: CGRect, using proxy: ChartProxy) -> Range<Int>? {
        guard visibleLength != nil, let positions = lineViewport?.positions, plot.width > container.width, container.width > 0,
            let first = positions.first, let last = positions.last,
            let leading = proxy.position(forX: first), let trailing = proxy.position(forX: last),
            leading.isFinite, trailing.isFinite, leading != trailing
        else { return nil }
        let direction: CGFloat = leading < trailing ? 1 : -1
        let start = direction * (container.minX - plot.minX)
        let end = direction * (container.maxX - plot.minX)
        guard start.isFinite, end.isFinite else { return nil }
        func coordinate(_ position: Domain) throws(ProjectionFailure) -> CGFloat {
            guard let x = proxy.position(forX: position), x.isFinite else { throw .unavailable }
            return x * direction
        }
        do {
            let lower = try positions.partitioningIndex { try coordinate($0) >= min(start, end) }
            let upper = try positions[lower...].partitioningIndex { try coordinate($0) > max(start, end) }
            return lower..<upper
        } catch {
            return nil
        }
    }

    private func visibleMarks(_ viewport: LineViewport, positions: Range<Int>) -> (lines: [Observation], gaps: [Gap], points: [Observation]) {
        var lines: [Observation] = []
        var gaps: [Gap] = []
        var points: [Observation] = []
        for (indices, ascending) in viewport.series {
            let ranks = viewport.ranks[indices]
            let slice: ArraySlice<Observation>
            if let ascending {
                let first = ranks.partitioningIndex { ascending ? $0 >= positions.lowerBound : $0 < positions.upperBound }
                let last = ranks[first...].partitioningIndex { ascending ? $0 >= positions.upperBound : $0 < positions.lowerBound }
                slice = observations[max(indices.lowerBound, first - 1)..<min(indices.upperBound, last + 1)]
            } else {
                slice = observations[indices]
            }
            lines.append(contentsOf: slice)
            points.append(contentsOf: slice.lazy.filter { viewport.points.contains($0) })
            for (previous, next) in zip(slice, slice.dropFirst()) where previous.run != next.run {
                gaps.append((previous.position, previous.value, next.run))
                gaps.append((next.position, next.value, next.run))
            }
        }
        return (lines, gaps, points)
    }

    private nonisolated static func distance(from start: Domain, to end: Domain) -> Double? {
        switch (start, end) {
            case (let start as Date, let end as Date): end.timeIntervalSince(start)
            case (let start as any BinaryFloatingPoint, let end as any BinaryFloatingPoint): Double(end) - Double(start)
            case (let start as any BinaryInteger, let end as any BinaryInteger):
                if let lower = Int128(exactly: start), let upper = Int128(exactly: end) { Double(upper - lower) } else { nil }
            default: nil
        }
    }

    // --- [SELECTION]

    private enum Inspection: Equatable {
        case pointer(Domain)
        case keyboard(Domain)
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @FocusState private var isFocused: Bool
    @State private var inspection: Inspection?
    @State private var pointerLocation: CGPoint?

    private var inspectedPosition: Domain? {
        guard isEnabled else { return nil }
        return switch inspection {
            case .pointer(let position) where showsHover && !suppressesPointerHover, .keyboard(let position) where isFocused: position
            default: nil
        }
    }

    private var keyboardInspectionValue: Text? {
        guard case .keyboard = inspection, let position = inspectedPosition, let values = readings[position] else { return nil }
        return values.reduce(inspectionHeading(position)) { summary, observation in
            Text("\(summary); \(inspectionReading(observation))", bundle: .module)
        }
    }

    private func inspectionHeading(_ position: Domain) -> Text {
        let label =
            (position as? Date).map { Text($0, format: Date.FormatStyle(date: .abbreviated, time: .standard)) }
            ?? Text(verbatim: String(describing: position))
        return Text("\(positionLabel): \(label)", bundle: .module)
    }

    private func inspectionReading(_ observation: Observation) -> Text {
        Text("\(Text(verbatim: observation.series)): \(Text(observation.value, format: .number))", bundle: .module)
    }

    private func nearestPosition(to coordinate: CGFloat, within viewport: ClosedRange<CGFloat>, using proxy: ChartProxy) -> Domain? {
        if !categories.isEmpty {
            let category = verticalDomain ? proxy.value(atY: coordinate, as: Domain.self) : proxy.value(atX: coordinate, as: Domain.self)
            guard let category, readings[category] != nil else { return nil }
            let center = verticalDomain ? proxy.position(forY: category) : proxy.position(forX: category)
            return center.map(viewport.contains) == true ? category : nil
        }
        let positions = readings.keys
        guard let first = positions.first, let last = positions.last,
            let start = proxy.position(forX: first), let end = proxy.position(forX: last), start.isFinite, end.isFinite
        else { return nil }
        let index = positions.partitioningIndex { position in
            guard let candidate = proxy.position(forX: position), candidate.isFinite else { return false }
            return start <= end ? candidate >= coordinate : candidate <= coordinate
        }
        let choices = positions[max(positions.startIndex, index - 1)..<min(positions.endIndex, index + 1)]
        let projected = choices.lazy.compactMap { (position: Domain) -> (position: Domain, distance: CGFloat)? in
            guard let candidate = proxy.position(forX: position), viewport.contains(candidate) else { return nil }
            return (position, abs(candidate - coordinate))
        }
        return projected.min { left, right in left.distance < right.distance }?.position
    }

    private func navigate(_ press: KeyPress) -> KeyPress.Result {
        guard isEnabled, isFocused, press.modifiers.isDisjoint(with: [.shift, .control, .option, .command]) else { return .ignored }
        let forward = verticalDomain ? press.key == .downArrow : (press.key == .rightArrow) == (layoutDirection == .leftToRight)
        let keys = readings.keys
        guard !keys.isEmpty else { return .ignored }
        let index =
            switch press.key {
                case .home: keys.startIndex
                case .end: keys.endIndex - 1
                default:
                    inspectedPosition.flatMap(readings.index(forKey:)).map { index in
                        min(keys.endIndex - 1, max(keys.startIndex, index + (forward ? 1 : -1)))
                    } ?? (forward ? keys.startIndex : keys.endIndex - 1)
            }
        let position = keys[index]
        inspection = .keyboard(position)
        if let visibleLength, let start = visibleStart {
            let offset =
                if let leading = categories.firstIndex(of: start), let target = categories.firstIndex(of: position) {
                    Double(target - leading) + 0.5
                } else {
                    Self.distance(from: start, to: position)
                }
            if let offset, !(0...visibleLength).contains(offset) { scrollPosition = position }
        }
        return .handled
    }

    private func trackPointer(_ phase: HoverPhase, plot: CGRect, container: CGRect, using proxy: ChartProxy) {
        switch phase {
            case .active(let local) where isEnabled && showsHover:
                let point = CGPoint(x: local.x + container.minX, y: local.y + container.minY)
                let moved = point != pointerLocation
                pointerLocation = point
                if case .keyboard = inspection, !moved || suppressesPointerHover { return }
                let viewport =
                    verticalDomain
                    ? (container.minY - plot.minY)...(container.maxY - plot.minY)
                    : (container.minX - plot.minX)...(container.maxX - plot.minX)
                let coordinate = verticalDomain ? point.y - plot.minY : point.x - plot.minX
                let selected = nearestPosition(to: coordinate, within: viewport, using: proxy)
                    .map(Inspection.pointer)
                if inspection != selected { inspection = selected }
            case .active, .ended:
                pointerLocation = nil
                if case .pointer = inspection { inspection = nil }
        }
    }

    private func clearInspection() {
        inspection = nil
        pointerLocation = nil
    }

    // --- [VIEW]

    public init(
        _ series: [ChartSeries<Position>],
        positionLabel: Text,
        valueLabel: Text,
        style: SeriesPlotStyle = .line(),
        seriesLabel: Text? = nil,
        baseline: Double? = nil,
        showsAxes: Bool = true,
        showsExtrema: Bool = false,
        showsHover: Bool = true,
    ) {
        var observations: [Observation] = []
        var isolated: [Observation] = []
        var gaps: [Gap] = []
        var seriesRanges: [Range<Int>] = []
        var nextSuffix: [String: Int] = [:]
        let names = Set(series.lazy.map(\.name))
        let (isLine, spacingInPoints): (Bool, CGFloat?) =
            switch style {
                case .line(_, _, let spacing): (true, spacing.flatMap { value in value.isFinite && value > 0 ? value : nil })
                default: (false, nil)
            }
        var hasMissing = false
        for item in series {
            let runs = item.samples.split { sample in
                hasMissing = hasMissing || (sample.position != nil && sample.value == nil)
                return sample.value == nil
            }
            guard !runs.isEmpty else { continue }
            let label = chartSeriesLabel(item.name, reserved: names, nextSuffix: &nextSuffix)
            let start = observations.count
            var previous: Observation?
            for samples in runs {
                let run = observations.count
                let points = samples.lazy.compactMap { sample -> Observation? in
                    guard let position = sample.position, let value = sample.value else { return nil }
                    return Observation(position: position.primitivePlottable, value: value, series: label, run: run)
                }
                observations.append(contentsOf: points)
                if isLine, let first = observations.dropFirst(run).first {
                    if let previous {
                        gaps.append((previous.position, previous.value, run))
                        gaps.append((first.position, first.value, run))
                    }
                    if observations.count - run == 1 { isolated.append(first) }
                    previous = observations.last
                }
            }
            seriesRanges.append(start..<observations.count)
        }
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
            } else { nil }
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
        self.style = style
        self.verticalDomain = verticalDomain
        self.positionLabel = positionLabel
        self.valueLabel = valueLabel
        self.seriesLabel = seriesLabel ?? Text("Series", bundle: .module)
        self.baseline = baseline.flatMap { value in value.isFinite ? value : nil }
        self.showsAxes = showsAxes
        self.showsHover = showsHover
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
                    if neighbors.allSatisfy({ previous, next in previous <= next }) { true } else if neighbors.allSatisfy({ previous, next in previous >= next }) { false } else { nil }
                return (indices, ascending)
            }
            let lower = min(extrema.low.value, self.baseline ?? extrema.low.value)
            let upper = max(extrema.high.value, self.baseline ?? extrema.high.value)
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

    public var body: some View {
        if observations.isEmpty {
            ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.xyaxis.line")
        } else {
            let spokenInspection = keyboardInspectionValue
            scaledChart
                .chartXAxis(showsAxes ? .visible : .hidden)
                .chartYAxis(showsAxes ? .visible : .hidden)
                .chartLegend(observations.first?.series != observations.last?.series ? .automatic : .hidden)
                .chartOverlay { proxy in
                    if showsHover || scrollDomain != nil {
                        GeometryReader { geometry in
                            if let anchor = proxy.plotFrame {
                                let plot = geometry[anchor]
                                let container = geometry[proxy.plotContainerFrame ?? anchor]
                                Color.clear
                                    .contentShape(Rectangle())
                                    .frame(width: container.width, height: container.height)
                                    .onContinuousHover { phase in
                                        trackPointer(phase, plot: plot, container: container, using: proxy)
                                    }
                                    .onChange(of: scrollDomain == nil ? 0 : container.width, initial: true) { _, width in
                                        plotWidth = width
                                    }
                                    .onChange(of: visiblePositions(in: container, plot: plot, using: proxy), initial: true) { _, positions in
                                        visiblePositions = positions
                                    }
                                    .onChange(of: container.minX - plot.minX) { _, _ in
                                        if case .pointer = inspection { inspection = nil }
                                    }
                                    .position(x: container.midX, y: container.midY)
                                    .allowsHitTesting(isEnabled && showsHover)
                                    .accessibilityHidden(true)
                            }
                        }
                    }
                }
                .focusable(isEnabled)
                .focused($isFocused)
                .accessibilityValue(spokenInspection ?? Text(verbatim: ""), isEnabled: spokenInspection != nil)
                .onKeyPress(
                    keys: verticalDomain ? [.upArrow, .downArrow, .home, .end] : [.leftArrow, .rightArrow, .home, .end],
                    phases: [.down, .repeat],
                ) { press in
                    navigate(press)
                }
                .onChange(of: showsHover) { _, showsHover in
                    if !showsHover {
                        pointerLocation = nil
                        if case .pointer = inspection { inspection = nil }
                    }
                }
                .onChange(of: isFocused) { _, focused in
                    if !focused, case .keyboard = inspection { inspection = nil }
                }
                .onChange(of: isEnabled) { _, enabled in
                    if !enabled { clearInspection() }
                }
                .onDisappear(perform: clearInspection)
        }
    }

    @ViewBuilder
    private var scaledChart: some View {
        if let scrollDomain, let start = visibleStart {
            let length = visibleLength
            domainChart
                .chartScrollableAxes(length == nil ? [] : .horizontal)
                .chartXVisibleDomain(length: length ?? scrollDomain.span)
                .chartScrollPosition(x: Binding(get: { visibleStart ?? start }, set: { scrollPosition = $0 }))
        } else {
            domainChart
        }
    }

    @ViewBuilder
    private var domainChart: some View {
        let range: PlotDimensionScaleRange = scrollDomain == nil ? .plotDimension : .plotDimension(padding: 0)
        if verticalDomain {
            plot.chartYScale(domain: Array(categories.reversed()), type: .category)
        } else if Self.isCategorical {
            plot.chartXScale(domain: categories.elements, range: range)
        } else if let extent {
            plot.chartXScale(domain: extent, range: range)
        } else {
            plot
        }
    }

    @ViewBuilder
    private var plot: some View {
        if let lineViewport {
            let positions = visibleLength == nil ? nil : visiblePositions
            chart(positions.map { visibleMarks(lineViewport, positions: $0) })
                .chartYScale(
                    domain: .automatic(dataType: Double.self) { domain in
                        domain = [lineViewport.values.lowerBound, lineViewport.values.upperBound]
                    }
                )
                .chartForegroundStyleScale(domain: lineViewport.names)
                .accessibilityRepresentation {
                    Chart { linePlot(observations, interpolation: .linear) }
                }
        } else {
            chart(nil)
        }
    }

    private func linePlot(_ lines: [Observation], interpolation: InterpolationMethod) -> some ChartContent {
        let x: PlottableProjection<Observation, Domain> = .value(positionLabel, \.position)
        let y: PlottableProjection<Observation, Double> = .value(valueLabel, \.value)
        let run: PlottableProjection<Observation, Int> = .value(Text("Run", bundle: .module), \.run)
        let series: PlottableProjection<Observation, String> = .value(seriesLabel, \.series)
        return LinePlot(lines, x: x, y: y, series: run)
            .foregroundStyle(by: series)
            .interpolationMethod(interpolation)
    }

    private func chart(_ visible: (lines: [Observation], gaps: [Gap], points: [Observation])?) -> some View {
        let x: PlottableProjection<Observation, Domain> = .value(positionLabel, \.position)
        let y: PlottableProjection<Observation, Double> = .value(valueLabel, \.value)
        let series: PlottableProjection<Observation, String> = .value(seriesLabel, \.series)
        return Chart {
            if let baseline {
                let position = PlottableValue.value(valueLabel, baseline)
                (verticalDomain ? RuleMark(x: position) : RuleMark(y: position))
                    .foregroundStyle(.secondary)
                    .lineStyle(StrokeStyle(dash: [3, 3]))
                    .accessibilityHidden(true)
            }
            switch style {
                case .groupedBars, .stackedBars, .horizontalBars:
                    let stacked =
                        switch style {
                            case .stackedBars, .horizontalBars(true): true
                            default: false
                        }
                    let bars = (verticalDomain ? BarPlot(observations, x: y, y: x) : BarPlot(observations, x: x, y: y)).foregroundStyle(by: series)
                    if stacked {
                        bars
                    } else {
                        bars.position(by: series, axis: verticalDomain ? .vertical : .horizontal)
                    }
                case .line(let interpolation, let area, _):
                    let runLabel = Text("Run", bundle: .module)
                    let run: PlottableProjection<Observation, Int> = .value(runLabel, \.run)
                    let lines = visible?.lines ?? observations
                    if area {
                        AreaPlot(lines, x: x, y: y, series: run, stacking: .unstacked)
                            .foregroundStyle(by: series)
                            .interpolationMethod(interpolation ?? .linear)
                            .opacity(0.2)
                            .accessibilityHidden(true)
                    }
                    LinePlot(visible?.gaps ?? gaps, x: .value(positionLabel, \.position), y: .value(valueLabel, \.value), series: .value(runLabel, \.run))
                        .interpolationMethod(.linear)
                        .foregroundStyle(.secondary)
                        .lineStyle(StrokeStyle(dash: [3, 3]))
                        .accessibilityHidden(true)
                    linePlot(lines, interpolation: interpolation ?? .linear)
                    PointPlot(visible?.points ?? points, x: x, y: y)
                        .foregroundStyle(by: series)
                        .accessibilityHidden(true)
            }
            if let inspected = inspectedPosition, let values = readings[inspected] {
                let position = PlottableValue.value(positionLabel, inspected)
                (verticalDomain ? RuleMark(y: position) : RuleMark(x: position))
                    .foregroundStyle(.secondary)
                    .annotation(position: verticalDomain ? .trailing : .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        VStack(alignment: .leading) {
                            inspectionHeading(inspected).fontWeight(.semibold)
                            ForEach(values.enumerated(), id: \.offset) { _, observation in
                                inspectionReading(observation)
                            }
                        }
                        .font(.caption)
                        .padding(6)
                        .background(.regularMaterial, in: .rect(cornerRadius: 6))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .accessibilityHidden(true)
            }
        }
    }
}

public struct Histogram: View {
    private let bins: [HistogramBin]

    public init(_ samples: [Double], binCount: Int? = nil) {
        bins = HistogramBin.counts(samples, binCount: binCount)
    }

    public var body: some View {
        if bins.isEmpty {
            ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.bar")
        } else {
            Chart(bins) { bin in
                BarMark(x: .value(Text("Value", bundle: .module), bin.range), y: .value(Text("Count", bundle: .module), bin.count))
            }
        }
    }
}

public struct ActivityHeatmap: View {
    // --- [DATA]

    private let dates: ActivityCalendar?
    private let daysByDate: [Date: ActivityDay]
    private let colors: [Color]
    private let dateFormat: Date.FormatStyle
    private let weekdays: [String]
    private let weekdayOrder: [Int]

    public init(_ days: [ActivityDay], range: ClosedRange<Date>, calendar: Calendar = .current, colors: [Color]? = nil) {
        self.colors =
            colors.flatMap { colors in colors.isEmpty ? nil : colors }
            ?? [.secondary.opacity(0.18), .accentColor.opacity(0.25), .accentColor.opacity(0.5), .accentColor.opacity(0.75), .accentColor]
        dateFormat = Date.FormatStyle(locale: calendar.locale ?? .autoupdatingCurrent, calendar: calendar, timeZone: calendar.timeZone)
        let weekdays = calendar.shortStandaloneWeekdaySymbols
        self.weekdays = weekdays
        weekdayOrder = weekdays.indices.map { ($0 + calendar.firstWeekday - 1) % weekdays.count + 1 }
        let dates = ActivityCalendar(range, calendar: calendar)
        self.dates = dates
        daysByDate =
            dates.map { dates -> [Date: ActivityDay] in
                days.reduce(into: [:]) { index, day in
                    if dates.days.contains(day.date) { index[calendar.startOfDay(for: day.date)] = day }
                }
            } ?? [:]
    }

    // --- [VIEWPORT]

    @ScaledMetric(relativeTo: .caption2) private var weekWidth: CGFloat = 13
    @State private var visibleWeekCount = 1
    @State private var scrollWeek = 0.0

    private func projection(
        _ dates: ActivityCalendar,
        weeks: ClosedRange<Int>,
    ) -> (cells: [ActivityCell], months: OrderedDictionary<Double, Date>) {
        let calendar = dates.calendar
        let dayFormat = dateFormat.month().day().year()
        var previousMonth = dates.week(at: weeks.lowerBound - 1).flatMap { priorWeek in
            calendar.dateInterval(of: .month, for: priorWeek.lowerBound)?.start
        }
        var months: OrderedDictionary<Double, Date> = [:]
        var cells: [ActivityCell] = []
        for index in weeks {
            guard let week = dates.week(at: index) else { continue }
            let month = calendar.dateInterval(of: .month, for: week.lowerBound)?.start
            if month != previousMonth { months[Double(index) + 0.5] = week.lowerBound }
            previousMonth = month
            let dates = sequence(first: week.lowerBound) { (date: Date) -> Date? in
                guard let end = calendar.dateInterval(of: .day, for: date)?.end, end > date, week.contains(end) else { return nil }
                return end
            }
            for date in dates {
                let input = daysByDate[date]
                let level = min(colors.count - 1, max(0, input?.level ?? 0))
                let label = input?.accessibilityLabel.map(Text.init(verbatim:)) ?? Text(date, format: dayFormat)
                cells.append(
                    ActivityCell(
                        week: Double(index),
                        weekday: calendar.component(.weekday, from: date),
                        color: colors[level],
                        label: label,
                        value: Text(level, format: .number),
                    )
                )
            }
        }
        return (cells, months)
    }

    // --- [VIEW]

    public var body: some View {
        if let dates {
            let weekWidth = weekWidth
            chart(dates)
                .chartLegend(position: .bottom, alignment: .trailing) { legend }
                .onGeometryChange(
                    for: Int.self,
                    of: { geometry in
                        max(1, Int(exactly: (geometry.size.width / weekWidth).rounded(.down)) ?? 1)
                    },
                    action: { visibleWeekCount = $0 },
                )
        } else {
            ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "calendar")
        }
    }

    private func chart(_ dates: ActivityCalendar) -> some View {
        let count = min(visibleWeekCount, dates.weekCount)
        let lastScrollWeek = dates.weekCount - count
        let first = min(lastScrollWeek, max(0, Int(exactly: scrollWeek.rounded(.down)) ?? 0))
        let weeks = max(0, first - 1)...min(dates.weekCount - 1, first + count)
        let (cells, months) = projection(dates, weeks: weeks)
        let weekLabel = Text("Week", bundle: .module)
        let plot = Chart {
            RectanglePlot(
                cells,
                xStart: .value(weekLabel, \.start),
                xEnd: .value(weekLabel, \.end),
                y: .value(Text("Weekday", bundle: .module), \.weekday),
                height: .ratio(CGFloat(ActivityCell.fillRatio)),
            )
            .foregroundStyle(\.color)
            .accessibilityLabel(\.label)
            .accessibilityValue(\.value)
        }
        let weekDomain: ClosedRange<Double> = 0...Double(dates.weekCount)
        let weekdayDomain: [Int] = weekdayOrder.reversed()
        let scaled =
            plot
            .chartXScale(domain: weekDomain, range: .plotDimension(padding: 0), type: .linear)
            .chartYScale(domain: weekdayDomain, type: .category)
        let axes: Axis.Set = lastScrollWeek > 0 ? .horizontal : []
        let viewport =
            scaled
            .chartScrollableAxes(axes)
            .chartXVisibleDomain(length: Double(count))
            .chartScrollPosition(x: $scrollWeek)
            .onChange(of: lastScrollWeek) { _, lastScrollWeek in
                scrollWeek = min(scrollWeek, Double(lastScrollWeek))
            }
        return viewport.chartXAxis {
            AxisMarks(values: Array(months.keys)) { tick in
                if let week = tick.as(Double.self), let date = months[week] {
                    AxisValueLabel { Text(date, format: dateFormat.month(.abbreviated)) }
                }
            }
        }
        .chartYAxis {
            AxisMarks(position: .leading, values: weekdayOrder) { tick in
                if let weekday = tick.as(Int.self), weekdays.indices.contains(weekday - 1) {
                    AxisValueLabel { Text(verbatim: weekdays[weekday - 1]) }
                }
            }
        }
    }

    private var legend: some View {
        HStack(spacing: 2) {
            Text("Less", bundle: .module)
            ForEach(colors.indices, id: \.self) { index in
                RoundedRectangle(cornerRadius: 2).fill(colors[index]).frame(width: 10, height: 10)
            }
            Text("More", bundle: .module)
        }
        .font(.caption2)
        .accessibilityHidden(true)
    }
}
