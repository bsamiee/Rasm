internal import Algorithms
public import Charts
internal import Effects
public import Foundation
internal import Interface
public import OrderedCollections
internal import Rendering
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
        let readings: [ChartReading.Entry] = (data.readings[position] ?? []).map { observation in .init(name: names[observation.series], text: text.value(observation.value)) }
        let missing = LocalizedStringResource("Missing", bundle: .module).resolved(in: locale)
        let absent: [ChartReading.Entry] = (data.missingSeries[position] ?? []).map { index in .init(name: data.series[index].name, text: missing) }
        let entries = readings + absent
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

    private enum Screen { case paper, drawing, drawn }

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
    @State private var screen = Screen.paper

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
        case let extremes?: chart.accessibilityChartDescriptor(speech(over: valueRange(over: [extremes.min.value, extremes.max.value]), extremes: extremes)).task {
                screen = screen == .paper ? .drawing : screen
            }
        }
    }

    private var chart: some View {
        let columns = chartStyle.columns(for: data.series.count, across: plot.size.width / pixelLength)
        let marks = marks(in: visibleLength == nil ? nil : plot.visible, columns: columns, size: plot.size)
        let readings = SeriesReadings(data, positions: positions, values: values, style: style, calendar: calendar)
        return shown(marks).chartOverlay { proxy in
            GeometryReader { geometry in
                let measured = measure(proxy, in: geometry)
                Color.clear.onChange(of: measured, initial: true) { plot = measured }
            }.allowsHitTesting(false).accessibilityHidden(true)
        }.chartInspection(readings, selection: selected).onChange(of: selected.wrappedValue) { _, position in reveal(position) }.chartAppearance(
            for: data, positions: positions, values: values, style: style
        ).chartExport(description?.title ?? values.title, table: table) { picture }
    }

    private var picture: some View {
        let size = chartStyle.export.map { export in CGSize(width: export.width * export.scale, height: export.height * export.scale) } ?? .zero
        let marks = marks(in: nil, columns: chartStyle.columns(for: data.series.count, across: size.width), size: size)
        return domained(scaled(Chart { marks }, over: marks), padding: nil).chartAppearance(for: data, positions: positions, values: values, style: style)
    }

    private var table: @Sendable () -> [[String]] {
        let titles = (positions.title.resolved(in: locale), series.resolved(in: locale), values.title.resolved(in: locale))
        return { [data] in data.table(positions: titles.0, series: titles.1, values: titles.2) }
    }

    private func marks(in visible: ClosedRange<Double>?, columns: Int, size: CGSize) -> SeriesMarks<Position> {
        SeriesMarks(
            data, titles: (Text(positions.title), Text(values.title), Text(series)), style: style, guides: guides, visible: visible, columns: columns, plotSize: size,
            differentiatesWithoutColor: differentiatesWithoutColor, chartStyle: chartStyle, theme: theme)
    }

    private func scaled(_ chart: some View, over marks: SeriesMarks<Position>) -> some View {
        let drawn = style.isLine ? data.extremes.map { ends in [ends.min.value, ends.max.value] } ?? [] : marks.bars.flatMap { bar in [bar.low, bar.high] }
        return chart.modifier(SeriesValueScale(domain: valueDomain, range: valueRange(over: drawn), isVertical: style.isVertical))
    }

    private func valueRange(over drawn: [Double]) -> ClosedRange<Double> {
        let startsAtZero = style.lineOptions?.area ?? true
        let stated = guides.compactMap { guide -> Double? in
            switch guide.anchor {
            case .value(let value) where value.isFinite: value
            case .at, .after, .value: nil
            }
        }
        let base: [Double] = startsAtZero ? [0] : []
        let ends = (stated + base + drawn).minAndMax()
        return valueDomain ?? ends.map { ends in ends.min...ends.max } ?? 0...1
    }

    // --- [SCREEN]

    @ContentBuilder private func shown(_ marks: SeriesMarks<Position>) -> some View {
        switch screen != .paper && (data.isOrdered || !style.isLine) {
        case true:
            let chart = Chart {
                switch screen {
                case .paper, .drawing: marks
                case .drawn: marks.captions
                }
            }
            scrolled(scaled(chart, over: marks)).chartOverlay { proxy in GeometryReader { geometry in drawing(of: marks, on: proxy, in: geometry) }.allowsHitTesting(false) }
                .accessibilityRepresentation { scrolled(scaled(Chart { marks.spoken }, over: marks)) }
        case false: scrolled(scaled(Chart { marks }, over: marks))
        }
    }

    @ContentBuilder private func drawing(of marks: SeriesMarks<Position>, on proxy: ChartProxy, in geometry: GeometryProxy) -> some View {
        let frames = ChartPlotFrames(proxy, in: geometry)
        let place = frames.flatMap { frames in frame(of: frames, on: proxy) }
        let size = frames?.container.size ?? .zero
        let layers = Result { () throws(RenderingError) in try place.map { place throws(RenderingError) in try marks.layers(on: place, over: size) } }
        switch (frames, place, layers) {
        case (let frames?, let place?, .success(let layers?)):
            let container = frames.container
            let margin = visibleLength == nil ? max(chartStyle.symbolSize, chartStyle.lineWidth) : 0
            PlotArea(place.widened(by: margin, around: size), onPresentation: { frame in show(frame) }) { layers }.frame(
                width: size.width + 2 * margin, height: size.height + 2 * margin
            ).position(x: container.midX, y: container.midY)
            switch screen {
            case .paper, .drawing: EmptyView()
            case .drawn: PaperContent(content: printed(marks, on: place, in: frames)).frame(width: size.width, height: size.height).position(x: container.midX, y: container.midY)
            }
        case (_, _, .failure): Color.clear.onAppear { screen = .paper }
        case (_, _, .success): EmptyView()
        }
    }

    private func printed(_ marks: SeriesMarks<Position>, on place: ChartFrame, in frames: ChartPlotFrames) -> some View {
        let (names, axis) = (data.names.keys.elements, style.isVertical ? place.across : place.up)
        let ends = min(axis.lowest, axis.highest)...max(axis.lowest, axis.highest)
        let chart = Chart { marks }.modifier(SeriesValueScale(domain: ends, range: ends, isVertical: style.isVertical))
        return domained(chart, padding: visibleLength == nil ? nil : 0).chartForegroundStyleScale(
            domain: names, range: theme.chartColors(for: names, overrides: data.statedColors), type: .category
        ).chartXAxis(.hidden).chartYAxis(.hidden).chartLegend(.hidden).frame(width: frames.plot.width, height: frames.plot.height).offset(
            x: frames.plot.minX - frames.container.minX, y: frames.plot.minY - frames.container.minY
        ).frame(width: frames.container.width, height: frames.container.height, alignment: .topLeading).clipped()
    }

    private func show(_ frame: Result<Void, RenderingError>) {
        switch frame {
        case .success: screen = .drawn
        case .failure: screen = .paper
        }
    }

    private func frame(of frames: ChartPlotFrames, on proxy: ChartProxy) -> ChartFrame? {
        let start = frames.plotPoint(at: frames.container.origin)
        let (across, up) = ([start.x, start.x + frames.container.width], [start.y + frames.container.height, start.y])
        func axis(_ ends: [Double?]) -> ChartAxis? {
            let ends = ends.compactMap(\.self)
            return ends.count == 2 && ends[0] != ends[1] ? ChartAxis(from: ends[0], to: ends[1]) : nil
        }
        func offset(at x: CGFloat) -> Double? { data.offset(atX: x, in: proxy) ?? proxy.value(atX: x, as: Position.PrimitivePlottable.self).flatMap(data.offset(of:)) }
        func band(at x: CGFloat) -> Double? { data.place(at: x, along: frames.plot.width) { position in proxy.position(forX: position) } }
        func row(at y: CGFloat) -> Double? { data.place(at: y, along: frames.plot.height) { position in proxy.position(forY: position) } }
        let axes: (across: ChartAxis?, up: ChartAxis?) =
            switch (style.isVertical, ChartData<Position>.isCategorical) {
            case (true, _): (axis(across.map { x in proxy.value(atX: x, as: Double.self) }), axis(up.map(row)))
            case (false, true): (axis(across.map(band)), axis(up.map { y in proxy.value(atY: y, as: Double.self) }))
            case (false, false): (axis(across.map(offset)), axis(up.map { y in proxy.value(atY: y, as: Double.self) }))
            }
        return frames.container.isEmpty ? nil : axes.across.flatMap { across in axes.up.map { up in ChartFrame(across: across, up: up) } }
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
        case (false, false, _): chart.modifier(SeriesBarScale(ends: style.isLine ? nil : data.barEnds, isDated: ChartData<Position>.isDated))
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
    let range: ClosedRange<Double>
    let isVertical: Bool

    private var ends: [Double] {
        let padding = range.lowerBound == range.upperBound ? max(0.5, abs(range.lowerBound) * 0.05) : 0
        return [range.lowerBound - padding, range.upperBound + padding]
    }

    func body(content: Content) -> some View {
        switch (domain, ends, isVertical) {
        case (let domain?, _, true): content.chartXScale(domain: domain)
        case (let domain?, _, false): content.chartYScale(domain: domain)
        case (nil, _, true): content.chartXScale(domain: .automatic(dataType: Double.self) { (domain: inout [Double]) in domain = ends })
        case (nil, _, false): content.chartYScale(domain: .automatic(dataType: Double.self) { (domain: inout [Double]) in domain = ends })
        }
    }
}

private struct SeriesBarScale: ViewModifier {
    let ends: ClosedRange<Double>?
    let isDated: Bool

    func body(content: Content) -> some View {
        switch (ends, isDated) {
        case (let ends?, true): content.chartXScale(domain: Date(timeIntervalSinceReferenceDate: ends.lowerBound)...Date(timeIntervalSinceReferenceDate: ends.upperBound))
        case (let ends?, false): content.chartXScale(domain: ends)
        case (nil, _): content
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

    fileprivate func place(at point: CGFloat, along length: CGFloat, _ coordinate: (Position.PrimitivePlottable) -> CGFloat?) -> Double {
        switch (supplied.first.flatMap(coordinate), supplied.last.flatMap(coordinate)) {
        case (let first?, let last?) where first != last: Double((point - first) / (last - first)) * Double(supplied.count - 1)
        default: Double(point / length * CGFloat(max(1, supplied.count))) - 0.5
        }
    }
}

extension ChartFrame {
    fileprivate func widened(by margin: CGFloat, around size: CGSize) -> Self {
        func beyond(_ axis: ChartAxis, over length: CGFloat) -> ChartAxis {
            let rest = (axis.highest - axis.lowest) * Double(margin / length)
            return ChartAxis(from: axis.lowest - rest, to: axis.highest + rest)
        }
        return ChartFrame(across: beyond(across, over: size.width), up: beyond(up, over: size.height))
    }
}
