internal import Algorithms
public import Charts
internal import Concurrency
internal import Effects
internal import Encoding
public import Foundation
internal import Interface
internal import MemberwiseInit
@unsafe @preconcurrency internal import Metal
public import OrderedCollections
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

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
        let index = domain.firstIndex(of: position) ?? domain.partitioningIndex { $0 >= position }
        let neighbors = domain[max(0, index - 1)..<min(domain.count, index + 2)].filter { $0 != position }
        let format = (position as? Date).map { dateFormat(for: $0, beside: neighbors.compactMap { $0 as? Date }) }
        func named(_ key: Position.PrimitivePlottable) -> String {
            let stated = positions.text.flatMap { text in Position(primitivePlottable: key).map { text($0, locale) } }
            return stated ?? format.flatMap { format in (key as? Date).map(format.format) } ?? number(key)
        }
        let name = named(position)
        return format != nil && neighbors.contains { named($0) == name } ? ChartSpeech.numbered(name, at: supplied?.firstIndex(of: position) ?? index, in: locale) : name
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
        return data.isBanded(on: axis)
            ? proxy.value(at: along, on: axis, as: Position.PrimitivePlottable.self).flatMap { key in
                positions.contains(key) && proxy.interval(of: key, on: axis)?.contains(along) == true && coordinate(of: key, in: proxy) != nil ? key : nil
            } : data.offset(atX: along, in: proxy).flatMap { place in data.nearest(to: place) { key in coordinate(of: key, in: proxy).map { abs(Double($0 - along)) } } }
    }

    public func coordinate(of position: Position.PrimitivePlottable, in proxy: ChartProxy) -> CGFloat? {
        let axis = style.positionAxis
        let bars = style.usesNativeStack ? nil : segments[position]
        let spans = bars?.compactMap { bar in data.interval(of: bar, on: axis, direction: direction, in: proxy) }.filter { span in visible?.overlaps(span) != false }
        let mark = data.isBanded(on: axis) ? proxy.interval(of: position, on: axis) : data.coordinate(of: position, in: proxy).flatMap { place in place.isFinite ? place...place : nil }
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
                    proxy.foregroundStyle(for: item.id).map { style in (coordinate: coordinate, style: style) }
                }
            }
        }
    }
}

@MemberwiseInit(.public) public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private struct Lead {
        let key: Position.PrimitivePlottable
        var rest = 0.0
    }

    private struct Plot: Equatable {
        var frames: ChartPlotFrames?
        var mapping: ChartDomains.Mapping?
        var frame: ChartFrame?
        var origin: Position.PrimitivePlottable?
        var visible: ClosedRange<Double>?
        var size: CGSize { frames?.container.size ?? .zero }
    }

    private struct Picture {
        let id = UUID()
        let drawing: SeriesMarks<Position>.Drawing
        let device: any MTLDevice
        let layers: [any ChartLayer]
        var isPresented = false
    }

    @Init(.ignore) @Environment(\.self) private var environment
    @Init(.ignore) @Environment(\.chartDescription) private var description
    @Init(.ignore) @Environment(\.chartDomains) private var domains
    @Init(.ignore) @Environment(\.effectFailures) private var failures
    @Init(.ignore) @State private var pinned: Position.PrimitivePlottable? = nil
    @Init(.ignore) @State private var scrolled: Lead? = nil
    @Init(.ignore) @State private var plot = Plot()
    @Init(.ignore) @State private var picture: Picture? = nil

    @Init(.public, label: "_") private let data: ChartData<Position>
    @Init(.public) private let positions: ChartDimension<Position>
    @Init(.public) private let values: ChartDimension<Double>
    @Init(.public, default: nil) private let series: LocalizedStringResource?
    @Init(.public, default: SeriesPlotStyle.line()) private let style: SeriesPlotStyle
    @Init(.public, default: []) private let guides: [ChartGuide<Position>]
    @Init(.public, default: nil) private let valueDomain: ClosedRange<Double>?
    @Init(.public, default: nil) private let selection: Binding<Position?>?
    @Init(.public, default: nil) private let scroll: Binding<Position.PrimitivePlottable>?

    private var selected: Binding<Position.PrimitivePlottable?> {
        selection.map { selection in
            Binding(
                get: { selection.wrappedValue?.primitivePlottable },
                set: { position in
                    switch position.map(Position.init(primitivePlottable:)) {
                    case .some(nil): ()
                    case .some(let value?): selection.wrappedValue = value
                    case nil: selection.wrappedValue = nil
                    }
                })
        } ?? $pinned
    }

    private var text: SeriesText<Position> {
        SeriesText(positions: positions, values: values, domain: data.positions, locale: environment.locale, calendar: environment.displayedCalendar, supplied: data.supplied)
    }

    private var seriesTitle: LocalizedStringResource { series ?? LocalizedStringResource("Series", bundle: .module) }

    // --- [PRESENTATION]

    public var body: some View {
        let isEmpty = data.positions.isEmpty
        Group { if isEmpty { ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.xyaxis.line") } else { chart(of: shown) } }.chartExport(
            description?.title ?? values.title, table: table
        ) { picture(of: data) }.transformEnvironment(\.chartStyle.export) { $0 = isEmpty ? nil : $0 }
    }

    private func chart(of data: ChartData<Position>) -> some View {
        let length = domains?.held.map(\.length) ?? visibleLength
        let marks = marks(of: data, in: length != nil && plot.origin == data.origin ? plot.visible : nil, size: plot.size, scale: environment.displayScale)
        let bounds = domains?.held ?? bounds(of: marks, on: data, length: length)
        let readings = SeriesReadings(data, text: text, style: style, visible: plot.frames?.interval(on: style.positionAxis), direction: environment.layoutDirection, rows: marks.rows)
        let margin = length == nil ? max(environment.chartStyle.symbolSize, environment.chartStyle.lineWidth) : 0
        let drawing = isDrawable ? plot.frame.map { frame in marks.drawing(on: frame, over: plot.size, widenedBy: margin, in: environment) } : nil
        let current = picture.flatMap { picture in picture.drawing == drawing ? picture : nil }
        let inspected = presented(Chart { marks.content(current?.isPresented == true ? .captions : .drawn) }, of: data, within: bounds, onScroll: { place in move(to: place, on: data) })
            .accessibilityRepresentation { presented(Chart { marks.content(.printed) }, of: data, within: bounds).accessibilityChartDescriptor(speech(of: data, within: bounds)) }.chartInspection(
                readings, selection: selected,
                drawing: { proxy, frames in
                    measurement(of: data, within: bounds, on: proxy, frames: frames)
                    frames.flatMap { frames in current.map { picture in surface(picture, of: marks, on: data, within: bounds, in: frames, margin: margin) } }
                })
        return inspected.task(id: drawing) { await prepare(drawing) }.onChange(of: selected.wrappedValue) { _, position in reveal(position, within: bounds) }.onChange(of: length != nil, initial: true)
        { reveal(selected.wrappedValue, within: bounds) }
    }

    private func picture(of data: ChartData<Position>) -> some View {
        let export = environment.chartStyle.export ?? ChartStyle.Export()
        let marks = marks(of: data, in: nil, size: CGSize(width: export.width, height: export.height), scale: export.scale)
        return presented(Chart { marks }, of: data, within: bounds(of: marks, on: data, length: nil))
    }

    private var table: @Sendable () -> [[String]] {
        let locale = environment.locale
        let titles = (positions.title.resolved(in: locale), seriesTitle.resolved(in: locale), values.title.resolved(in: locale))
        return { [data] in data.table(positions: titles.0, series: titles.1, values: titles.2, includingGaps: true, locale: locale) }
    }

    private func marks(of data: ChartData<Position>, in visible: ClosedRange<Double>?, size: CGSize, scale: CGFloat) -> SeriesMarks<Position> {
        let settings = environment.chartStyle
        let columns = settings.columns(for: data.series.count, across: size.width * scale)
        let rows = SeriesMarks<Position>.Slice(data, style: style, visible: visible, columns: columns, size: size, filling: settings.barFillRatio)
        return SeriesMarks(
            data, text: text, series: seriesTitle, style: style, guides: guides, rows: rows, differentiatesWithoutColor: environment.accessibilityDifferentiateWithoutColor, chartStyle: settings,
            theme: environment.theme)
    }

    private func presented(_ chart: some View, of data: ChartData<Position>, within bounds: ChartDomains.Bounds, onScroll: @escaping @MainActor (Double?) -> Void = { _ in }) -> some View {
        scrolling(domained(chart, of: data, within: bounds), over: data, within: bounds, onScroll: onScroll).chartAppearance(for: data, positions: positions, values: values, style: style)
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
        let up = (places.filter(\.isLevel).map(\.place) + (startsAtZero ? [0] : []) + extremes).extent
        let across = isBanded ? -0.5...(Double(data.supplied.count) - 0.5) : ends.extent ?? 0...1
        let limits = isBanded ? nil : domains?.limits
        let position = (limits?.fitted(data.positions.compactMap(data.offset(of:)), on: .horizontal, suggesting: across) ?? across).widened
        let value = (valueDomain ?? limits?.fitted(data.samples(in: nil).map(\.value), on: .vertical, suggesting: up) ?? up ?? 0...1).widened
        let isLevel = style.positionAxis == .vertical
        return ChartDomains.Bounds(x: isLevel ? value : position, y: isLevel ? position : value, length: length, leading: length.map { _ in leading(on: data) })
    }

    private func domained(_ chart: some View, of data: ChartData<Position>, within bounds: ChartDomains.Bounds) -> some View {
        let isLevel = style.positionAxis == .vertical
        let settings = environment.chartStyle
        let range = PlotDimensionScaleRange.plotDimension(padding: bounds.length == nil ? max(0, settings.symbolSize, settings.lineWidth) / 2 : 0)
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
        case (.vertical, _, _): chart.chartYScale(domain: Array(data.supplied.reversed()), type: .category)
        case (.horizontal, true, _): chart.chartXScale(domain: data.supplied.elements, range: range, type: .category)
        case (.horizontal, false, true):
            chart.chartXScale(domain: Date(timeIntervalSinceReferenceDate: domain.lowerBound)...Date(timeIntervalSinceReferenceDate: domain.upperBound), range: range, type: .date)
        case (.horizontal, false, false): chart.chartXScale(domain: domain, range: range, type: .linear)
        }
    }

    // --- [SCREEN]

    private var isDrawable: Bool {
        switch style {
        case .bars: !style.usesNativeStack
        case .points: domains == nil
        case .line: data.isOrdered
        }
    }

    private func prepare(_ drawing: SeriesMarks<Position>.Drawing?) async {
        let failure = await RenderingError.failure { () async throws(RenderingError) in
            let made = try await drawing?.prepared()
            try RenderingError.checkCancellation()
            picture = drawing.flatMap { drawing in made.map { made in Picture(drawing: drawing, device: made.device, layers: made.layers) } }
        }
        failures?.found([failure].compactMap(\.self))
    }

    private func present(_ result: Result<Void, RenderingError>?, of id: UUID) {
        let isPresented = if case .success? = result { true } else { false }
        picture?.isPresented = picture?.id == id ? isPresented : picture?.isPresented == true
    }

    private func measurement(of data: ChartData<Position>, within bounds: ChartDomains.Bounds, on proxy: ChartProxy, frames: ChartPlotFrames?) -> some View {
        let measured =
            frames.map { frames in
                Plot(
                    frames: frames, mapping: domains.map { _ in ChartDomains.Mapping(proxy, in: frames) }, frame: frame(of: data, in: frames, on: proxy), origin: data.origin,
                    visible: [frames.visible.minX, frames.visible.maxX].compactMap { x in data.offset(atX: x, in: proxy) }.extent)
            } ?? Plot()
        return Color.clear.onChange(of: measured, initial: true) {
            plot = measured
            domains?.measure(measured.mapping, bounds: bounds) { value in reveal(data.position(at: value), within: bounds) }
        }.onDisappear { domains?.measure(nil, bounds: bounds) { _ in } }
    }

    private func frame(of data: ChartData<Position>, in frames: ChartPlotFrames, on proxy: ChartProxy) -> ChartFrame? {
        let (axis, shown) = (style.positionAxis, frames.visible)
        let (across, up) = ([shown.minX, shown.maxX], [shown.maxY, shown.minY])
        let band = data.supplied.first.flatMap { key in data.band(for: key, on: axis, direction: environment.layoutDirection, in: proxy) }
        func place(_ point: CGFloat) -> Double? { data.isBanded(on: axis) ? band.map { center, edge in Double((point - center) / (2 * (edge - center))) } : data.offset(atX: point, in: proxy) }
        func scale(_ ends: [Double]) -> ChartAxis? { ends.count == 2 && ends[0] != ends[1] ? ChartAxis(from: ends[0], to: ends[1]) : nil }
        let positions = scale((axis == .vertical ? up : across).compactMap(place))
        let values = scale((axis == .vertical ? across : up).compactMap { point in proxy.value(at: point, on: axis == .vertical ? .horizontal : .vertical, as: Double.self) })
        return positions.flatMap { positions in values.map { values in axis == .vertical ? ChartFrame(across: values, up: positions) : ChartFrame(across: positions, up: values) } }
    }

    private func surface(
        _ picture: Picture, of marks: SeriesMarks<Position>, on data: ChartData<Position>, within bounds: ChartDomains.Bounds, in frames: ChartPlotFrames, margin: CGFloat
    ) -> some View {
        let (ids, plot, shown) = (data.series.map(\.id), frames.plot, frames.visible.insetBy(dx: -margin, dy: -margin))
        let colors = environment.resolvedPalette.chartColors(for: ids, overrides: data.statedColors)
        let printed = domained(Chart { marks.content(.printed) }, of: data, within: bounds).chartForegroundStyleScale(domain: ids, range: colors, type: .category).chartXAxis(.hidden).chartYAxis(
            .hidden
        ).chartLegend(.hidden).frame(width: plot.width, height: plot.height).position(x: plot.width / 2 - shown.minX, y: plot.height / 2 - shown.minY).frame(width: shown.width, height: shown.height)
            .clipped()
        return ZStack {
            PlotArea(picture.drawing.frame, device: picture.device, onPresentation: { result in present(result, of: picture.id) }) { picture.layers }.id(picture.id)
            picture.isPresented ? PaperContent { printed } : nil
        }.frame(width: shown.width, height: shown.height).position(x: frames.container.midX, y: frames.container.midY)
    }

    // --- [SCROLLING]

    private var visibleLength: Double? {
        let width = style.lineOptions?.spacing.flatMap { data.scrollWidth(spacing: $0, limit: environment.chartStyle.maximumScrollWidth) }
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
        let next: Position.PrimitivePlottable? = domains?.held == nil ? place.flatMap(data.position(at:)) : nil
        let lead: Lead? = next.flatMap { key in data.offset(of: key).flatMap { start in place.map { place in Lead(key: key, rest: place - start) } } }
        scrolled = lead ?? scrolled
        switch next {
        case let key? where key != scroll?.wrappedValue: scroll?.wrappedValue = key
        case .some, nil: ()
        }
    }

    private func reveal(_ position: Position.PrimitivePlottable?, within bounds: ChartDomains.Bounds) {
        let data = shown
        let leading = leading(on: data)
        let start = position.flatMap(data.offset(of:)).flatMap { place in bounds.length.flatMap { length in place < leading ? place : place > leading + length ? place - length : nil } }
        move(to: ChartData<Position>.isCategorical ? start?.rounded(.up) : start, on: data)
    }

    // --- [SPEECH]

    private func speech(of data: ChartData<Position>, within bounds: ChartDomains.Bounds) -> ChartSpeech {
        data.speech(
            as: text, style: style, columns: environment.chartStyle.columns(for: data.series.count, across: nil), range: style.positionAxis == .vertical ? bounds.x : bounds.y,
            description: description, direction: environment.layoutDirection)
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
        let ends = [bar.start, bar.end].compactMap { edge -> CGFloat? in
            isBanded(on: axis)
                ? band.map { center, trailing in center + 2 * (trailing - center) * CGFloat(edge - bar.observation.offset) }
                : Self.isDated ? proxy.position(forX: Date(timeIntervalSinceReferenceDate: edge)) : proxy.position(forX: edge)
        }.filter(\.isFinite)
        return ends.count == 2 ? ends.extent : nil
    }

    fileprivate func band(for key: Position.PrimitivePlottable, on axis: Axis, direction: LayoutDirection, in proxy: ChartProxy) -> (center: CGFloat, edge: CGFloat)? {
        switch (supplied.firstIndex(of: key), proxy.interval(of: key, on: axis), proxy.coordinate(of: key, on: axis)) {
        case (let index?, let span?, let center?) where span.lowerBound < span.upperBound && center.isFinite:
            let neighbor = index + 1 < supplied.count ? (key: supplied[index + 1], follows: true) : index > 0 ? (key: supplied[index - 1], follows: false) : nil
            let ascends: Bool? = neighbor.map { neighbor in proxy.coordinate(of: neighbor.key, on: axis).map { ($0 > center) == neighbor.follows } } ?? (axis == .vertical || direction == .leftToRight)
            return ascends.map { (center, $0 ? span.upperBound : span.lowerBound) }
        default: return nil
        }
    }
}
