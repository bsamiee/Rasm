internal import Algorithms
public import Charts
public import Foundation
internal import Interface
public import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

struct SeriesText<Position: Plottable & Sendable>: Sendable where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    let positions: ChartDimension<Position>
    let values: ChartDimension<Double>
    let domain: OrderedSet<Position.PrimitivePlottable>
    let locale: Locale
    let calendar: Calendar

    func value(_ value: Double) -> String { values.text?(value, locale) ?? value.formatted(.number.locale(locale)) }

    func position(_ position: Position.PrimitivePlottable) -> String {
        let stated = positions.text.flatMap { text in Position(primitivePlottable: position).map { position in text(position, locale) } }
        return stated ?? described(position)
    }

    func heading(_ position: Position.PrimitivePlottable) -> String {
        LocalizedStringResource("\(positions.title.resolved(in: locale)): \(self.position(position))", bundle: .module).resolved(in: locale)
    }

    private func described(_ position: Position.PrimitivePlottable) -> String {
        switch position {
        case let date as Date:
            let index = domain.firstIndex(of: position) ?? domain.partitioningIndex { $0 >= position }
            let nearby = domain[max(0, index - 1)..<min(domain.count, index + 2)]
            let showsTime = domain.count < 2 || nearby.lazy.compactMap { $0 as? Date }.contains { $0 != date && calendar.isDate($0, inSameDayAs: date) }
            return Date.FormatStyle(date: .abbreviated, time: showsTime ? .standard : .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone).format(date)
        case let value as any BinaryInteger: return integer(value)
        case let value as any BinaryFloatingPoint: return number(value)
        default: return String(describing: position)
        }
    }

    private func integer<Number: BinaryInteger>(_ value: Number) -> String { IntegerFormatStyle<Number>(locale: locale).format(value) }

    private func number<Number: BinaryFloatingPoint>(_ value: Number) -> String { FloatingPointFormatStyle<Number>(locale: locale).format(value) }
}

public struct SeriesReadings<Position: Plottable & Sendable>: ChartReadings, ~Sendable where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private let data: ChartData<Position>
    private let dimensions: (positions: ChartDimension<Position>, values: ChartDimension<Double>)
    private let style: SeriesPlotStyle
    private let calendar: Calendar

    public init(_ data: ChartData<Position>, positions: ChartDimension<Position>, values: ChartDimension<Double>, style: SeriesPlotStyle = .line(), calendar: Calendar = .autoupdatingCurrent) {
        self.data = data
        dimensions = (positions, values)
        self.style = style
        self.calendar = calendar
    }

    public var axes: Axis.Set { style.isVertical ? .vertical : .horizontal }
    public var positions: OrderedSet<Position.PrimitivePlottable> { style.isVertical ? data.supplied : data.positions }

    public func position(at point: CGPoint, in proxy: ChartProxy) -> Position.PrimitivePlottable? {
        let plotted = style.isVertical ? proxy.value(atY: point.y, as: Position.PrimitivePlottable.self) : proxy.value(atX: point.x, as: Position.PrimitivePlottable.self)
        return switch style.isVertical || ChartData<Position>.isCategorical {
        case true: plotted
        case false: (plotted.flatMap(data.offset(of:)) ?? data.offset(atX: point.x, in: proxy)).flatMap(data.nearest(to:))
        }
    }

    public func coordinate(of position: Position.PrimitivePlottable, in proxy: ChartProxy) -> CGFloat? { style.isVertical ? proxy.position(forY: position) : proxy.position(forX: position) }

    public func reading(of position: Position.PrimitivePlottable, in locale: Locale) -> ChartReading? {
        let text = SeriesText(positions: dimensions.positions, values: dimensions.values, domain: data.positions, locale: locale, calendar: calendar)
        let names = data.names
        let readings = (data.readings[position] ?? []).map { observation in ChartReading.Entry(name: names[observation.series], text: text.value(observation.value)) }
        let missing = LocalizedStringResource("Missing", bundle: .module).resolved(in: locale)
        let entries = readings + (data.missingSeries[position] ?? []).map { index in ChartReading.Entry(name: data.series[index].name, text: missing) }
        return switch entries {
        case [] where !data.supplied.contains(position): nil
        case []: ChartReading(heading: text.heading(position), entries: [.init(text: missing)])
        default: ChartReading(heading: text.heading(position), entries: entries)
        }
    }

    public func marks(of position: Position.PrimitivePlottable, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] {
        let observations = style.isLine ? data.readings[position] ?? [] : []
        return observations.compactMap { observation in
            proxy.position(forY: observation.value).flatMap { coordinate in proxy.foregroundStyle(for: observation.series).map { style in (coordinate: coordinate, style: style) } }
        }
    }
}

public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private struct Plot: Equatable {
        var size = CGSize.zero
        var visible: ClosedRange<Double>?
    }

    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiatesWithoutColor
    @Environment(\.chartDescription) private var description
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.theme) private var theme
    @Environment(\.zonedCalendar) private var calendar
    @State private var pinned: Position.PrimitivePlottable?
    @State private var scrollPosition: Position.PrimitivePlottable?
    @State private var plot = Plot()

    private let data: ChartData<Position>
    private let positions: ChartDimension<Position>
    private let values: ChartDimension<Double>
    private let series: LocalizedStringResource
    private let style: SeriesPlotStyle
    private let guides: [ChartGuide<Position>]
    private let valueDomain: ClosedRange<Double>?
    private let selection: Binding<Position?>?
    private let scroll: Binding<Position.PrimitivePlottable>?

    public init(
        _ data: ChartData<Position>, positions: ChartDimension<Position>, values: ChartDimension<Double>, series: LocalizedStringResource? = nil, style: SeriesPlotStyle = .line(),
        guides: [ChartGuide<Position>] = [], valueDomain: ClosedRange<Double>? = nil, selection: Binding<Position?>? = nil, scroll: Binding<Position.PrimitivePlottable>? = nil
    ) {
        self.data = data
        self.positions = positions
        self.values = values
        self.series = series ?? LocalizedStringResource("Series", bundle: .module)
        self.style = style
        self.guides = guides
        self.valueDomain = valueDomain
        self.selection = selection
        self.scroll = scroll
    }

    private var selected: Binding<Position.PrimitivePlottable?> {
        selection.map { selection in Binding(get: { selection.wrappedValue?.primitivePlottable }, set: { position in selection.wrappedValue = position.flatMap(Position.init(primitivePlottable:)) }) }
            ?? $pinned
    }

    // --- [PRESENTATION]

    public var body: some View {
        switch data.extremes {
        case nil: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.xyaxis.line")
        case let extremes?:
            let range = valueRange(over: extremes)
            chart(over: range).accessibilityChartDescriptor(speech(over: range, extremes: extremes))
        }
    }

    private func chart(over range: ClosedRange<Double>) -> some View {
        let columns = chartStyle.columns(for: data.series.count, across: plot.size.width / pixelLength)
        let marks = marks(in: visibleLength == nil ? nil : plot.visible, columns: columns, size: plot.size, over: range)
        let readings = SeriesReadings(data, positions: positions, values: values, style: style, calendar: calendar)
        return scrolled(marks).chartOverlay { proxy in
            GeometryReader { geometry in
                let measured = measure(proxy, in: geometry)
                Color.clear.onChange(of: measured, initial: true) { plot = measured }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.chartInspection(readings, selection: selected).onChange(of: selected.wrappedValue) { _, position in reveal(position) }.chartAppearance(
            for: data, positions: positions, values: values, style: style
        ).chartExport(description?.title ?? values.title, table: table) { picture(over: range) }
    }

    private func picture(over range: ClosedRange<Double>) -> some View {
        let size = chartStyle.export.map { export in CGSize(width: export.width * export.scale, height: export.height * export.scale) } ?? .zero
        let marks = marks(in: nil, columns: chartStyle.columns(for: data.series.count, across: size.width), size: size, over: range)
        return domained(marks, padding: nil).chartAppearance(for: data, positions: positions, values: values, style: style)
    }

    private var table: @Sendable () -> [[String]] {
        let titles = (positions.title.resolved(in: locale), series.resolved(in: locale), values.title.resolved(in: locale))
        return { [data] in data.table(positions: titles.0, series: titles.1, values: titles.2) }
    }

    private func marks(in visible: ClosedRange<Double>?, columns: Int, size: CGSize, over range: ClosedRange<Double>) -> some View {
        Chart {
            SeriesMarks(
                data, titles: (Text(positions.title), Text(values.title), Text(series)), style: style, guides: guides, visible: visible, columns: columns, plotSize: size,
                differentiatesWithoutColor: differentiatesWithoutColor, chartStyle: chartStyle, theme: theme)
        }.modifier(SeriesValueScale(domain: valueDomain, range: style.isLine ? range : nil, isVertical: style.isVertical))
    }

    private func valueRange(over extremes: (min: ChartData<Position>.Observation, max: ChartData<Position>.Observation)) -> ClosedRange<Double> {
        let startsAtZero = style.lineOptions?.area ?? true
        let stated = guides.compactMap { guide -> Double? in
            switch guide.anchor {
            case .value(let value) where value.isFinite: value
            case .at, .after, .value: nil
            }
        }
        let ends = (stated + (startsAtZero ? [0] : []) + [extremes.min.value, extremes.max.value]).minAndMax()
        return valueDomain ?? ends.map { ends in ends.min...ends.max } ?? 0...1
    }

    // --- [SCROLLING]

    private var visibleLength: Double? {
        let width = style.lineOptions?.spacing.flatMap { data.scrollWidth(spacing: $0, limit: chartStyle.maximumScrollWidth) }
        let span = ChartData<Position>.isCategorical ? Double(data.positions.count) : data.extent.flatMap { extent in ChartData<Position>.distance(from: extent.lowerBound, to: extent.upperBound) }
        return width.flatMap { width in plot.size.width > 0 && plot.size.width < width ? span.map { span in span * Double(plot.size.width / width) } : nil }
    }

    @ContentBuilder private func scrolled(_ chart: some View) -> some View {
        switch (visibleLength, data.positions.first) {
        case (let length?, let first?):
            domained(chart, padding: 0).chartScrollableAxes(.horizontal).chartXVisibleDomain(length: length).chartScrollPosition(
                x: Binding(get: { scroll?.wrappedValue ?? scrollPosition ?? first }, set: { position in move(to: position) }))
        default: domained(chart, padding: nil)
        }
    }

    @ContentBuilder private func domained(_ chart: some View, padding: CGFloat?) -> some View {
        let range: PlotDimensionScaleRange = padding.map { padding -> PlotDimensionScaleRange in .plotDimension(padding: padding) } ?? .plotDimension
        switch (style.isVertical, ChartData<Position>.isCategorical, data.extent) {
        case (true, _, _): chart.chartYScale(domain: Array(data.supplied.reversed()), type: .category)
        case (false, true, _): chart.chartXScale(domain: data.positions.elements, range: range)
        case (false, false, let extent?) where style.isLine: chart.chartXScale(domain: extent, range: range)
        case (false, false, _): chart
        }
    }

    private func move(to position: Position.PrimitivePlottable) {
        switch scroll {
        case let scroll?: scroll.wrappedValue = position
        case nil: scrollPosition = position
        }
    }

    private func reveal(_ position: Position.PrimitivePlottable?) {
        switch (position, position.flatMap(data.offset(of:)), visibleLength == nil ? nil : plot.visible) {
        case (let position?, let offset?, let visible?) where !visible.contains(offset): move(to: position)
        default: ()
        }
    }

    private func measure(_ proxy: ChartProxy, in geometry: GeometryProxy) -> Plot {
        ChartPlotFrames(proxy, in: geometry).map { frames in
            let left = frames.plotPoint(at: frames.container.origin).x
            let ends = [left, left + frames.container.width].compactMap { x in data.offset(atX: x, in: proxy) }.minAndMax()
            return Plot(size: frames.container.size, visible: ends.map { ends in ends.min...ends.max })
        } ?? Plot()
    }

    // --- [SPEECH]

    private func speech(over range: ClosedRange<Double>, extremes: (min: ChartData<Position>.Observation, max: ChartData<Position>.Observation)) -> ChartSpeech {
        let text = SeriesText(positions: positions, values: values, domain: data.positions, locale: locale, calendar: calendar)
        let lowest = (value: text.value(extremes.min.value), position: text.position(extremes.min.position))
        let highest = (value: text.value(extremes.max.value), position: text.position(extremes.max.position))
        let summary = LocalizedStringResource("Lowest \(lowest.value) at \(lowest.position), highest \(highest.value) at \(highest.position)", bundle: .module)
        let columns = chartStyle.columns(for: data.series.count, across: plot.size.width / pixelLength)
        return ChartSpeech(
            title: (description?.title ?? values.title).resolved(in: locale), summary: (description?.summary ?? summary).resolved(in: locale),
            axisTitles: (positions.title.resolved(in: locale), values.title.resolved(in: locale)), valueRange: range, valueText: { value in text.value(value) }, layoutDirection: layoutDirection,
            content: { [data, style] in data.spoken(as: text, style: style, columns: columns) })
    }
}

private struct SeriesValueScale: ViewModifier {
    let domain: ClosedRange<Double>?
    let range: ClosedRange<Double>?
    let isVertical: Bool

    func body(content: Content) -> some View {
        switch (domain, range, isVertical) {
        case (let domain?, _, true): content.chartXScale(domain: domain)
        case (let domain?, _, false): content.chartYScale(domain: domain)
        case (nil, let range?, _):
            let padding = range.lowerBound == range.upperBound ? max(0.5, abs(range.lowerBound) * 0.05) : 0
            content.chartYScale(domain: .automatic(dataType: Double.self) { (domain: inout [Double]) in domain = [range.lowerBound - padding, range.upperBound + padding] })
        case (nil, nil, _): content
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartData {
    func spoken(as text: SeriesText<Position>, style: SeriesPlotStyle, columns: Int) -> (axis: ChartSpeech.Axis, series: [ChartSpeech.Series]) {
        let domain = offsetRange
        let numeric = style.isVertical || Self.isCategorical ? nil : domain
        let axis: ChartSpeech.Axis =
            switch numeric {
            case let range?: .numeric(range: range) { offset in position(at: offset).map(text.position) ?? text.value(offset) }
            case nil: .categorical((style.isVertical ? supplied : positions).map(text.position))
            }
        func place(_ position: Position.PrimitivePlottable, at offset: Double) -> ChartSpeech.Place { numeric == nil ? .category(text.position(position)) : .number(offset) }
        let spoken = series.lazy.filter { !$0.observations.isEmpty || !$0.gaps.isEmpty }.map { item in
            let width = max(1, columns)
            let kept = style.isLine ? item.thinned(Array(item.observations.indices), over: domain, columns: width, preservingRuns: true).map { item.observations[$0] } : item.observations
            let runs = kept.chunked(on: \.run)
            let continuous = style.isLine && runs.contains { $0.1.count > 1 } && runs.dropLast().allSatisfy { item.gaps[$0.0] != nil }
            let missing = item.gaps.values.reduce(0) { count, gap in count + gap.count }
            let stride = style.isLine && missing > width ? 1 + (missing - 1) / width : 1
            func gap(after run: Int?) -> [(x: ChartSpeech.Place, y: Double?)] {
                (item.gaps[run] ?? []).striding(by: stride).compactMap { position in offset(of: position).map { (place(position, at: $0), nil) } }
            }
            let points =
                gap(after: nil)
                + runs.flatMap { run, observations in observations.map { observation in (x: place(observation.position, at: observation.offset), y: Optional(observation.value)) } + gap(after: run) }
            return ChartSpeech.Series(name: item.name, isContinuous: continuous, points: points)
        }
        return (axis, Array(spoken))
    }

    fileprivate func offset(atX x: CGFloat, in proxy: ChartProxy) -> Double? {
        func end(_ position: Position.PrimitivePlottable?) -> (x: CGFloat, offset: Double)? {
            position.flatMap { position in proxy.position(forX: position).flatMap { x in offset(of: position).map { offset in (x, offset) } } }
        }
        return switch (end(positions.first), end(positions.last)) {
        case (let first?, let last?) where first.x != last.x: first.offset + Double((x - first.x) / (last.x - first.x)) * (last.offset - first.offset)
        default: nil
        }
    }
}
