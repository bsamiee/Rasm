internal import Algorithms
public import Charts
internal import Concurrency
public import Effects
internal import Encoding
public import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import OrderedCollections
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private struct Lead {
        let key: Position.PrimitivePlottable
        var rest = 0.0
    }

    private struct Plot: Equatable {
        var frames: ChartPlotFrames?
        var mapping: ChartDomains.Mapping?
        var bounds: ChartDomains.Bounds?
        var frame: ChartFrame?
        var origin: Position.PrimitivePlottable?
        var visible: ClosedRange<Double>?

        var size: CGSize { frames?.container.size ?? .zero }
    }

    private struct Input: Equatable {
        let data: ChartData<Position>
        let plot: Plot
        let visible: ClosedRange<Double>?
        let drawing: SeriesMarks<Position>.Drawing
        let configuration: MetalSurfaceConfiguration
        let device: ObjectIdentifier?
        let direction: LayoutDirection
        let scale: CGFloat
    }

    private struct Picture {
        let id: UUID
        let input: Input
        let columns: [SeriesMarks<Position>.Columns]
        let device: any MTLDevice
        let layers: [any ChartLayer]
        var isPresented = false
    }

    @Init(.ignore) @Environment(\.chartStyle) private var chartStyle
    @Init(.ignore) @Environment(\.theme) private var theme
    @Init(.ignore) @Environment(\.resolvedPalette) private var palette
    @Init(.ignore) @Environment(\.locale) private var locale
    @Init(.ignore) @Environment(\.displayedCalendar) private var calendar
    @Init(.ignore) @Environment(\.displayScale) private var displayScale
    @Init(.ignore) @Environment(\.layoutDirection) private var direction
    @Init(.ignore) @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiates
    @Init(.ignore) @Environment(\.chartDescription) private var description
    @Init(.ignore) @Environment(\.chartDomains) private var domains
    @Init(.ignore) @Environment(\.effectFailures) private var failures
    @Init(.ignore) @Environment(\.effectRenderer) private var renderer

    @Init(.ignore) @State private var pinned: Position.PrimitivePlottable? = nil
    @Init(.ignore) @State private var scrolled: Lead? = nil
    @Init(.ignore) @State private var plot = Plot()
    @Init(.ignore) @State private var picture: Picture? = nil
    @Init(.ignore) @State private var invocation: UUID? = nil

    @Init(.public, label: "_") private let data: ChartData<Position>
    @Init(.public) private let positions: ChartDimension<Position>
    @Init(.public) private let values: ChartDimension<Double>
    @Init(.public, default: nil) private let series: LocalizedStringResource?
    @Init(.public, default: SeriesPlotStyle.line()) private let style: SeriesPlotStyle
    @Init(.public, default: []) private let guides: [ChartGuide<Position>]
    @Init(.public, default: nil) private let valueDomain: ClosedRange<Double>?
    @Init(.public, default: nil) private let selection: Binding<Position?>?
    @Init(.public, default: nil) private let scroll: Binding<Position.PrimitivePlottable>?
    @Init(.public, default: MetalSurfaceConfiguration()) private let configuration: MetalSurfaceConfiguration
    @Init(.public, default: nil) private let device: (any MTLDevice)?

    private var selected: Binding<Position.PrimitivePlottable?> { selection?.chartPosition(reading: { $0.primitivePlottable }, storing: { Position(primitivePlottable: $0) }) ?? $pinned }

    private var text: SeriesText<Position> { SeriesText(positions: positions, values: values, domain: data.positions, locale: locale, calendar: calendar, supplied: data.supplied) }

    private var seriesTitle: LocalizedStringResource { series ?? LocalizedStringResource("Series", bundle: .module) }
    private var target: (any MTLDevice)? { device ?? renderer?.device }

    // --- [PRESENTATION]

    public var body: some View {
        if data.positions.isEmpty { chartStyle.empty(symbol: "chart.xyaxis.line") } else { chart(of: shown).chartExport(description?.title ?? values.title, table: table) { picture(of: data) } }
    }

    private var table: @Sendable () -> [[String]] {
        let locale = locale
        let titles = (positions.title.resolved(in: locale), seriesTitle.resolved(in: locale), values.title.resolved(in: locale))
        return { [data] in data.table(positions: titles.0, series: titles.1, values: titles.2, includingGaps: true, locale: locale) }
    }

    private func chart(of data: ChartData<Position>) -> some View {
        let length = domains?.held.map(\.length) ?? visibleLength
        let visible = length != nil && plot.origin == data.origin ? plot.visible : nil
        let cached = picture?.input
        let reusable =
            cached?.plot == plot && cached?.visible == visible && cached?.scale == displayScale && cached?.drawing.style == style && cached?.drawing.settings == chartStyle.marks
            && cached?.data == data
        let marks = marks(of: data, in: visible, size: plot.size, scale: displayScale, reusing: reusable ? cached?.drawing.rows : nil)
        let bounds = domains?.held ?? bounds(of: marks, on: data, length: length)
        let readings = SeriesReadings(data, text: text, style: style, visible: plot.frames?.interval(on: style.positionAxis), direction: direction, rows: marks.rows)
        let margin = length == nil ? chartStyle.marks.margin : 0
        let input =
            isDrawable(marks.rows)
            ? plot.frame.map { frame in
                Input(
                    data: data, plot: plot, visible: visible, drawing: marks.drawing(on: frame, over: plot.size, widenedBy: margin, palette: palette), configuration: configuration,
                    device: target.map(ObjectIdentifier.init), direction: direction, scale: displayScale)
            } : nil
        let current = picture.flatMap { picture in picture.id == invocation && picture.input == input ? picture : nil }
        let inspected = presented(Chart { marks.content(current?.isPresented == true ? .captions : .drawn) }, of: data, within: bounds, onScroll: { place in move(to: place, on: data) })
            .accessibilityRepresentation { presented(Chart { marks.content(.printed) }, of: data, within: bounds).accessibilityChartDescriptor(speech(of: data, within: bounds)) }.chartInspection(
                readings, selection: selected,
                drawing: { proxy, frames in
                    measurement(of: data, within: bounds, on: proxy, frames: frames)
                    frames.flatMap { frames in picture.map { picture in surface(picture, of: marks, on: data, within: bounds, in: frames, margin: margin).opacity(current == nil ? 0 : 1) } }
                })
        let pin = length == nil || plot.frames == nil ? nil : selected.wrappedValue.flatMap { data.positions.contains($0) ? $0 : nil }
        return inspected.task(id: input) { await prepare(input) }.onDisappear { (plot, picture, invocation) = (Plot(), nil, nil) }.onChange(of: pin, initial: true) { _, position in
            reveal(position, within: bounds)
        }
    }

    private func picture(of data: ChartData<Position>) -> some View {
        let export = chartStyle.export ?? ChartStyle.Export()
        let marks = marks(of: data, in: nil, size: CGSize(width: export.width, height: export.height), scale: export.scale)
        return presented(Chart { marks }, of: data, within: bounds(of: marks, on: data, length: nil))
    }

    private func marks(of data: ChartData<Position>, in visible: ClosedRange<Double>?, size: CGSize, scale: CGFloat, reusing cached: SeriesMarks<Position>.Slice? = nil) -> SeriesMarks<Position> {
        let settings = chartStyle.marks
        let columns = settings.columns(for: data.series.count, across: size.width * scale)
        let rows = cached ?? SeriesMarks<Position>.Slice(data, style: style, visible: visible, columns: columns, size: size, filling: settings.barFillRatio, symbolSize: settings.symbolSize)
        return SeriesMarks(data, text: text, series: seriesTitle, style: style, guides: guides, rows: rows, differentiatesWithoutColor: differentiates, chartStyle: settings, theme: theme)
    }

    private func presented(_ chart: some View, of data: ChartData<Position>, within bounds: ChartDomains.Bounds, onScroll: @escaping @MainActor (Double?) -> Void = { _ in }) -> some View {
        scrolling(domained(chart, of: data, within: bounds), over: data, within: bounds, onScroll: onScroll).chartAppearance(for: data, positions: positions, values: values, style: style)
    }

    private func speech(of data: ChartData<Position>, within bounds: ChartDomains.Bounds) -> ChartSpeech {
        data.speech(
            as: text, style: style, columns: chartStyle.marks.columns(for: data.series.count, across: nil), range: style.positionAxis == .vertical ? bounds.x : bounds.y, description: description,
            direction: direction)
    }

    // --- [SCALES]

    private func bounds(of marks: SeriesMarks<Position>, on data: ChartData<Position>, length: Double?) -> ChartDomains.Bounds {
        let isBanded = data.isBanded(on: style.positionAxis)
        let places = guides.compactMap { guide in data.place(of: guide.anchor, on: style.positionAxis) }
        let (observed, startsAtZero): (ClosedRange<Double>?, Bool) =
            switch style {
            case .bars: (data.barEnds, true)
            case .line(_, let area, _, _, _): (data.offsetRange, area)
            case .points: (data.offsetRange, false)
            }
        let ends = [observed, positions.span].compactMap(\.self).flatMap { [$0.lowerBound, $0.upperBound] } + places.filter { !$0.isLevel }.map(\.place)
        let extremes = marks.rows.span.map { [$0.lowerBound, $0.upperBound] } ?? [data.extremes?.min.value, data.extremes?.max.value].compactMap(\.self)
        let levels = [values.span?.lowerBound, values.span?.upperBound, startsAtZero ? 0 : nil].compactMap(\.self)
        let up = (places.filter(\.isLevel).map(\.place) + levels + extremes).extent
        let across = isBanded ? -0.5...(Double(data.supplied.count) - 0.5) : ends.extent ?? 0...1
        let limits = isBanded ? nil : domains?.limits
        let offsets = data.positions.lazy.compactMap(data.offset(of:))
        let ordinates = data.series.lazy.flatMap { $0.occurrences.lazy.compactMap(\.value) }
        let position = (limits?.fitted(offsets, on: .horizontal, suggesting: across) ?? across).widened
        let value = (valueDomain ?? limits?.fitted(ordinates, on: .vertical, suggesting: up) ?? up ?? 0...1).widened
        let isLevel = style.positionAxis == .vertical
        return ChartDomains.Bounds(x: isLevel ? value : position, y: isLevel ? position : value, length: length, leading: length.map { _ in leading(on: data) })
    }

    private func domained(_ chart: some View, of data: ChartData<Position>, within bounds: ChartDomains.Bounds) -> some View {
        let isLevel = style.positionAxis == .vertical
        let range = PlotDimensionScaleRange.plotDimension(padding: bounds.length == nil ? chartStyle.marks.margin / 2 : 0)
        let isInferred = style.usesNativeStack && valueDomain == nil
        return positioned(leveled(chart, within: isInferred ? nil : isLevel ? bounds.x : bounds.y, over: range), of: data, within: isLevel ? bounds.y : bounds.x, over: range)
    }

    @ContentBuilder private func leveled(_ chart: some View, within domain: ClosedRange<Double>?, over range: PlotDimensionScaleRange) -> some View {
        switch (style.positionAxis, domain) {
        case (.horizontal, let domain?): chart.chartYScale(domain: domain, range: range, type: .linear)
        case (.vertical, let domain?): chart.chartXScale(domain: domain, range: range, type: .linear)
        case (.horizontal, nil): chart.chartYScale(range: range, type: .linear)
        case (.vertical, nil): chart.chartXScale(range: range, type: .linear)
        }
    }

    @ContentBuilder private func positioned(_ chart: some View, of data: ChartData<Position>, within domain: ClosedRange<Double>, over range: PlotDimensionScaleRange) -> some View {
        switch (style.positionAxis, ChartData<Position>.isCategorical, ChartData<Position>.isDated) {
        case (.vertical, false, _): chart.chartYScale(domain: data.supplied.indices.reversed().map(ChartBand.init), range: range)
        case (.vertical, true, _): chart.chartYScale(domain: Array(data.supplied.reversed()), range: range)
        case (.horizontal, true, _): chart.chartXScale(domain: data.supplied.elements, range: range)
        case (.horizontal, false, true):
            chart.chartXScale(domain: Date(timeIntervalSinceReferenceDate: domain.lowerBound)...Date(timeIntervalSinceReferenceDate: domain.upperBound), range: range, type: .date)
        case (.horizontal, false, false): chart.chartXScale(domain: domain, range: range, type: .linear)
        }
    }

    // --- [SCREEN]

    private func isDrawable(_ rows: SeriesMarks<Position>.Slice) -> Bool {
        switch style {
        case .bars: !style.usesNativeStack
        case .points: rows.points.count > max(0, chartStyle.marks.maximumVisibleMarks ?? chartStyle.marks.defaultMarkBudget)
        case .line: data.isOrdered
        }
    }

    private func prepare(_ input: Input?) async {
        let id = UUID()
        invocation = id
        switch input {
        case nil: picture = nil
        case let input?:
            let result = await Result { () async throws(RenderingError) in
                let selected: any MTLDevice =
                    switch target {
                    case let device?: device
                    case nil: try Renderer.shared.device
                    }
                let previous = picture.flatMap { picture in picture.device === selected ? picture.columns : nil } ?? []
                let made = try await input.drawing.prepared(on: selected, reusing: previous)
                try RenderingError.checkCancellation()
                return Picture(id: id, input: input, columns: made.columns, device: selected, layers: made.layers)
            }
            switch result {
            case _ where Task.isCancelled || id != invocation: ()
            case .success(let next): picture = next.layers.isEmpty ? nil : next
            case .failure(let error):
                picture = nil
                failures?.found([error])
            }
        }
    }

    private func present(_ result: Result<Void, RenderingError>?, of id: UUID) {
        let presented = result?.success != nil
        switch picture {
        case let current? where current.id == id && invocation == id && current.isPresented != presented: withTransaction(Transaction(animation: nil)) { picture?.isPresented = presented }
        default: ()
        }
    }

    private func measurement(of data: ChartData<Position>, within bounds: ChartDomains.Bounds, on proxy: ChartProxy, frames: ChartPlotFrames?) -> some View {
        let measured =
            frames.map { frames in
                Plot(
                    frames: frames, mapping: domains.map { _ in ChartDomains.Mapping(proxy, in: frames) }, bounds: domains == nil ? nil : bounds, frame: frame(of: data, in: frames, on: proxy),
                    origin: data.origin, visible: bounds.length.flatMap { _ in [frames.visible.minX, frames.visible.maxX].compactMap { x in data.offset(atX: x, in: proxy) }.extent })
            } ?? Plot()
        return Color.clear.onChange(of: measured, initial: true) {
            plot = measured
            domains?.measure(measured.mapping, bounds: bounds) { value in reveal(data.position(at: value), within: bounds) }
        }.onDisappear { domains?.measure(nil, bounds: bounds) { _ in } }
    }

    private func frame(of data: ChartData<Position>, in frames: ChartPlotFrames, on proxy: ChartProxy) -> ChartFrame? {
        let (axis, shown) = (style.positionAxis, frames.visible)
        let (across, up) = ([shown.minX, shown.maxX], [shown.maxY, shown.minY])
        let isBanded = data.isBanded(on: axis)
        let band = isBanded ? data.supplied.first.flatMap { key in data.band(for: key, on: axis, direction: direction, in: proxy) } : nil
        func place(_ point: CGFloat) -> Double? { isBanded ? band.map { center, edge in Double((point - center) / (2 * (edge - center))) } : data.offset(atX: point, in: proxy) }
        func scale(_ extent: [CGFloat], _ value: (CGFloat) -> Double?) -> ChartAxis? {
            let ends = extent.compactMap(value)
            let center = value((extent[0] + extent[1]) / 2)
            switch center {
            case let middle? where ends.count == 2 && ends[0] != ends[1] && ends.allSatisfy(\.isFinite):
                let axis = ChartAxis(from: ends[0], to: ends[1])
                let share = (middle - axis.lowest) / (axis.highest - axis.lowest)
                let error = abs(share - 0.5) * Double(abs(extent[1] - extent[0]) * displayScale)
                return axis.lowest.isFinite && axis.highest.isFinite && error < 0.5 ? axis : nil
            case .some, nil: return nil
            }
        }
        let positions = scale(axis == .vertical ? up : across, place)
        let values = scale(axis == .vertical ? across : up) { point in proxy.value(at: point, on: axis == .vertical ? .horizontal : .vertical, as: Double.self) }
        return positions.flatMap { positions in values.map { values in axis == .vertical ? ChartFrame(across: values, up: positions) : ChartFrame(across: positions, up: values) } }
    }

    private func surface(
        _ picture: Picture, of marks: SeriesMarks<Position>, on data: ChartData<Position>, within bounds: ChartDomains.Bounds, in frames: ChartPlotFrames, margin: CGFloat
    ) -> some View {
        let (ids, plot, shown) = (data.series.map(\.id), frames.plot, frames.visible.insetBy(dx: -margin, dy: -margin))
        let colors = palette.chartColors(for: ids, overrides: data.statedColors)
        func printed() -> some View {
            domained(Chart { marks.content(.printed) }, of: data, within: bounds).chartForegroundStyleScale(domain: ids.map(ChartBand.init), range: colors).chartXAxis(.hidden).chartYAxis(.hidden)
                .chartLegend(.hidden).frame(width: plot.width, height: plot.height).position(x: plot.width / 2 - shown.minX, y: plot.height / 2 - shown.minY).frame(
                    width: shown.width, height: shown.height
                ).clipped()
        }
        return ZStack {
            PlotArea(
                picture.input.drawing.frame, configuration: picture.input.configuration, device: picture.device, revision: picture.id, onPresentation: { result in present(result, of: picture.id) }
            ) { picture.layers }
            picture.isPresented ? PaperContent { printed() } : nil
        }.frame(width: shown.width, height: shown.height).position(x: frames.container.midX, y: frames.container.midY)
    }

    // --- [SCROLLING]

    private var visibleLength: Double? {
        let width = style.lineOptions?.spacing.flatMap { data.scrollWidth(spacing: $0, limit: chartStyle.maximumScrollWidth) }
        let span = ChartData<Position>.isCategorical ? Double(data.positions.count) : data.offsetRange.map { $0.upperBound - $0.lowerBound }
        return width.flatMap { width in plot.size.width > 0 && plot.size.width < width ? span.map { $0 * Double(plot.size.width / width) } : nil }
    }

    private var lead: Lead? {
        let stated = scroll?.wrappedValue
        return stated == nil || scrolled?.key == stated ? scrolled : stated.map { key in Lead(key: key) }
    }

    private var shown: ChartData<Position> { visibleLength == nil ? data : data.relative(to: lead?.key) }

    private func leading(on data: ChartData<Position>) -> Double { lead.flatMap { lead in data.offset(of: lead.key).map { start in start + lead.rest } } ?? data.offsetRange?.lowerBound ?? 0 }

    @ContentBuilder private func scrolling(_ chart: some View, over data: ChartData<Position>, within bounds: ChartDomains.Bounds, onScroll: @escaping @MainActor (Double?) -> Void) -> some View {
        switch (bounds.length, bounds.leading, bounds.leading.flatMap(data.position(at:))) {
        case (let length?, let leading?, let key?):
            let scrollable = chart.chartScrollableAxes(.horizontal).chartXVisibleDomain(length: length)
            if ChartData<Position>.isNumeric {
                scrollable.chartScrollPosition(x: Binding(get: { leading }, set: { place in onScroll(place) }))
            } else {
                scrollable.chartScrollPosition(x: Binding(get: { key }, set: { key in onScroll(data.offset(of: key)) }))
            }
        default: chart
        }
    }

    private func move(to place: Double?, on data: ChartData<Position>) {
        let key = place.flatMap(data.position(at:))
        switch (place, key, key.flatMap(data.offset(of:))) {
        case (let place?, let key?, let start?) where domains?.held == nil && plot.frames != nil:
            scrolled = Lead(key: key, rest: place - start)
            scroll?.commit(key)
        default: ()
        }
    }

    private func reveal(_ position: Position.PrimitivePlottable?, within bounds: ChartDomains.Bounds) {
        let data = shown
        let leading = leading(on: data)
        let start = position.flatMap(data.offset(of:)).flatMap { place in bounds.length.flatMap { length in place < leading ? place : place > leading + length ? place - length : nil } }
        move(to: ChartData<Position>.isCategorical ? start?.rounded(.up) : start, on: data)
    }
}

public struct SeriesReadings<Position: Plottable & Sendable>: ChartReadings, Sendable where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private let data: ChartData<Position>
    private let dimensions: (positions: ChartDimension<Position>, values: ChartDimension<Double>)
    private let style: SeriesPlotStyle
    private let calendar: Calendar
    private var segments: [Position.PrimitivePlottable: [SeriesMarks<Position>.Mark]] = [:]
    private var visible: ClosedRange<CGFloat>?
    private var direction = LayoutDirection.leftToRight

    public init(_ data: ChartData<Position>, positions: ChartDimension<Position>, values: ChartDimension<Double>, style: SeriesPlotStyle = .line(), calendar: Calendar = .autoupdatingCurrent) {
        (self.data, dimensions, self.style, self.calendar) = (data, (positions, values), style, calendar)
    }

    init(_ data: ChartData<Position>, text: SeriesText<Position>, style: SeriesPlotStyle, visible: ClosedRange<CGFloat>?, direction: LayoutDirection, rows: SeriesMarks<Position>.Slice) {
        self.init(data, positions: text.positions, values: text.values, style: style, calendar: text.calendar)
        (self.visible, self.direction, segments) = (visible, direction, rows.segments)
    }

    public var axes: Axis.Set { style.positionAxis == .vertical ? .vertical : .horizontal }
    public var positions: OrderedSet<Position.PrimitivePlottable> { style.positionAxis == .vertical ? data.supplied : data.positions }

    public func position(at point: CGPoint, in proxy: ChartProxy) -> Position.PrimitivePlottable? {
        let axis = style.positionAxis
        let along = axis == .vertical ? point.y : point.x
        func hit(_ key: Position.PrimitivePlottable) -> Position.PrimitivePlottable? {
            data.interval(of: key, on: axis, in: proxy)?.contains(along) == true && coordinate(of: key, in: proxy) != nil ? key : nil
        }
        return switch (axis, ChartData<Position>.isCategorical) {
        case (.horizontal, false): data.offset(atX: along, in: proxy).flatMap { place in data.nearest(to: place) { key in coordinate(of: key, in: proxy).map { abs(Double($0 - along)) } } }
        case (.vertical, false): proxy.value(atY: along, as: ChartBand.self).flatMap(data.position(in:)).flatMap(hit)
        case (_, true): proxy.value(at: along, on: axis, as: Position.PrimitivePlottable.self).flatMap(hit)
        }
    }

    public func coordinate(of position: Position.PrimitivePlottable, in proxy: ChartProxy) -> CGFloat? {
        let axis = style.positionAxis
        let bars = style.usesNativeStack ? nil : segments[position]
        let spans = bars?.compactMap { bar in data.interval(of: bar, on: axis, direction: direction, in: proxy) }.filter { span in visible?.overlaps(span) != false }
        let mark = data.isBanded(on: axis) ? data.interval(of: position, on: axis, in: proxy) : data.coordinate(of: position, in: proxy).flatMap { place in place.isFinite ? place...place : nil }
        let edges: [CGFloat] = (spans ?? [mark].compactMap(\.self)).flatMap { span in [span.lowerBound, span.upperBound] }
        let window: ClosedRange<CGFloat> = visible ?? -CGFloat.infinity...CGFloat.infinity
        return (edges.allSatisfy(\.isFinite) ? edges.extent : nil).flatMap { ends -> CGFloat? in
            let shown = ends.clamped(to: window)
            return window.overlaps(ends) ? shown.lowerBound / 2 + shown.upperBound / 2 : nil
        }
    }

    public func reading(of position: Position.PrimitivePlottable, in locale: Locale) -> ChartReading? {
        data.readings[position].map { bucket in
            let text = SeriesText(positions: dimensions.positions, values: dimensions.values, domain: data.positions, locale: locale, calendar: calendar, supplied: data.supplied)
            let missing = LocalizedStringResource("Missing", bundle: .module).resolved(in: locale)
            let entries = bucket.map { source in
                let item = data.series[source.series]
                return ChartReading.Entry(name: item.name, text: item.occurrences[source.ordinal].value.map(text.value) ?? missing)
            }
            return ChartReading(heading: text.heading(position), entries: entries)
        }
    }

    public func marks(of position: Position.PrimitivePlottable, in proxy: ChartProxy) -> [(coordinate: CGFloat, style: AnyShapeStyle)] {
        switch style {
        case .bars: []
        case .line, .points:
            data.readings[position, default: []].compactMap { source in
                let item = data.series[source.series]
                return item.occurrences[source.ordinal].value.flatMap { proxy.position(forY: $0) }.flatMap { coordinate in
                    proxy.foregroundStyle(for: ChartBand(item.id)).map { style in (coordinate: coordinate, style: style) }
                }
            }
        }
    }
}

@MemberwiseInit final class SeriesText<Position: Plottable & Sendable>: Hashable, Sendable where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    let positions: ChartDimension<Position>
    let values: ChartDimension<Double>
    let domain: OrderedSet<Position.PrimitivePlottable>
    let locale: Locale
    let calendar: Calendar
    @Init(default: nil) let supplied: OrderedSet<Position.PrimitivePlottable>?

    static func == (lhs: SeriesText, rhs: SeriesText) -> Bool { lhs === rhs }
    func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

    func value(_ value: Double) -> String { values.text?(value, locale) ?? value.formatted(.number.locale(locale)) }

    func position(_ position: Position.PrimitivePlottable) -> String {
        func stated(_ key: Position.PrimitivePlottable) -> String? { positions.text.flatMap { text in Position(primitivePlottable: key).map { text($0, locale) } } }
        switch position {
        case let date as Date:
            let index = domain.firstIndex(of: position) ?? domain.partitioningIndex { $0 >= position }
            let neighbors = domain[max(0, index - 1)..<min(domain.count, index + 2)].filter { $0 != position }
            let format = dateFormat(for: date, beside: neighbors.compactMap { $0 as? Date })
            func named(_ key: Position.PrimitivePlottable) -> String { stated(key) ?? (key as? Date).map(format.format) ?? number(key) }
            let name = named(position)
            return neighbors.contains { named($0) == name } ? ChartSpeech.numbered(name, at: supplied?.firstIndex(of: position) ?? index, in: locale) : name
        default: return stated(position) ?? number(position)
        }
    }

    func heading(_ position: Position.PrimitivePlottable) -> String {
        LocalizedStringResource("\(positions.title.resolved(in: locale)): \(self.position(position))", bundle: .module).resolved(in: locale)
    }

    private func dateFormat(for date: Date, beside neighbors: [Date]) -> Date.FormatStyle {
        let adjacent = neighbors.filter { calendar.isDate($0, inSameDayAs: date) }
        let showsTime = domain.count < 2 || !adjacent.isEmpty
        let day = showsTime ? calendar.dateInterval(of: .day, for: date) : nil
        let hours: [Int] =
            day.map { day in
                let first = domain.partitioningIndex { (($0 as? Date) ?? .distantPast) >= day.start }
                let end = domain.partitioningIndex { (($0 as? Date) ?? .distantPast) >= day.end }
                return [domain[first..<end].first, domain[first..<end].last].compactMap { key in (key as? Date).map(calendar.timeZone.secondsFromGMT(for:)) }
            } ?? []
        let format = Date.FormatStyle(date: .abbreviated, time: showsTime ? .standard : .omitted, locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let precise = adjacent.contains { abs($0.timeIntervalSince(date)) < 1 } ? format.secondFraction(.fractional(3)) : format
        return hours.first == hours.last ? precise : precise.timeZone(.localizedGMT(.short))
    }

    private func number(_ position: Position.PrimitivePlottable) -> String {
        func integer<Number: BinaryInteger>(_ value: Number) -> String { IntegerFormatStyle<Number>(locale: locale).format(value) }
        func real<Number: BinaryFloatingPoint>(_ value: Number) -> String { FloatingPointFormatStyle<Number>(locale: locale).format(value) }
        return switch position {
        case let value as any BinaryInteger: integer(value)
        case let value as any BinaryFloatingPoint: real(value)
        default: String(describing: position)
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartData {
    fileprivate func coordinate(of key: Position.PrimitivePlottable, in proxy: ChartProxy) -> CGFloat? {
        Self.isNumeric ? offset(of: key).flatMap { proxy.position(forX: $0) } : proxy.position(forX: key)
    }

    fileprivate func offset(atX x: CGFloat, in proxy: ChartProxy) -> Double? {
        Self.isNumeric ? proxy.value(atX: x, as: Double.self) : proxy.value(atX: x, as: Position.PrimitivePlottable.self).flatMap(offset(of:))
    }

    fileprivate func interval(of bar: SeriesMarks<Position>.Mark, on axis: Axis, direction: LayoutDirection, in proxy: ChartProxy) -> ClosedRange<CGFloat>? {
        let band = isBanded(on: axis) ? band(for: bar.observation.position, on: axis, direction: direction, in: proxy) : nil
        let ends = [bar.across.lowerBound, bar.across.upperBound].compactMap { edge -> CGFloat? in
            isBanded(on: axis)
                ? band.map { center, trailing in center + 2 * (trailing - center) * CGFloat(edge - bar.observation.offset) }
                : Self.isDated ? proxy.position(forX: Date(timeIntervalSinceReferenceDate: edge)) : proxy.position(forX: edge)
        }.filter(\.isFinite)
        return ends.count == 2 ? ends.extent : nil
    }

    fileprivate func interval(of key: Position.PrimitivePlottable, on axis: Axis, in proxy: ChartProxy) -> ClosedRange<CGFloat>? {
        supplied.firstIndex(of: key).flatMap { index in Self.isCategorical ? proxy.interval(of: key, on: axis) : proxy.positionRange(forY: ChartBand(index)) }
    }

    fileprivate func band(for key: Position.PrimitivePlottable, on axis: Axis, direction: LayoutDirection, in proxy: ChartProxy) -> (center: CGFloat, edge: CGFloat)? {
        func coordinate(at index: Int) -> CGFloat? { Self.isCategorical ? proxy.coordinate(of: supplied[index], on: axis) : proxy.position(forY: ChartBand(index)) }
        let index = supplied.firstIndex(of: key)
        switch (index, interval(of: key, on: axis, in: proxy), index.flatMap(coordinate(at:))) {
        case (let index?, let span?, let center?) where span.lowerBound < span.upperBound && center.isFinite:
            let neighbor = index + 1 < supplied.count ? index + 1 : index > 0 ? index - 1 : nil
            let ascends: Bool? = neighbor.map { neighbor in coordinate(at: neighbor).map { ($0 > center) == (neighbor > index) } } ?? (axis == .vertical || direction == .leftToRight)
            return ascends.map { (center, $0 ? span.upperBound : span.lowerBound) }
        default: return nil
        }
    }
}
