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

@MainActor public struct ChartLayers {
    private let underlay: AnyChartContent
    private let overlay: AnyChartContent
    private let backdrop: ((inout GraphicsContext, CGRect, ChartProxy) -> Void)?

    public init(
        @ChartContentBuilder underlay: () -> some ChartContent = { ChartContentBuilder.buildBlock() }, @ChartContentBuilder overlay: () -> some ChartContent = { ChartContentBuilder.buildBlock() },
        backdrop: ((inout GraphicsContext, CGRect, ChartProxy) -> Void)? = nil
    ) { (self.underlay, self.overlay, self.backdrop) = (AnyChartContent(erasing: underlay()), AnyChartContent(erasing: overlay()), backdrop) }

    @ContentBuilder static func chart(_ layers: Self?, @ChartContentBuilder marks: () -> some ChartContent) -> some View {
        let plot = Chart {
            layers?.underlay
            marks()
            layers?.overlay
        }
        if let draw = layers?.backdrop { plot.chartPlotBackground(draw: draw) } else { plot }
    }
}

@MemberwiseInit(.public) public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private struct Plot: Equatable {
        var frames: ChartPlotFrames?
        var mapping: ChartDomains.Mapping?
        var bounds: ChartDomains.Bounds?
        var frame: ChartFrame?
        var origin: Position.PrimitivePlottable?
        var projection: NumericScale.Position = .linear
        var visible: ClosedRange<Double>?

        var size: CGSize { frames?.container.size ?? .zero }
    }

    private struct Input: Equatable {
        let data: ChartData<Position>
        let size: CGSize
        let visible: ClosedRange<Double>?
        let drawing: SeriesMarks<Position>.Drawing
        let configuration: MetalSurfaceConfiguration
        let device: ObjectIdentifier?
        let direction: LayoutDirection
        let scale: CGFloat
    }

    private struct Picture {
        let id = UUID()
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
    @Init(.ignore) @State private var scrolled: (key: Position.PrimitivePlottable, rest: Double)? = nil
    @Init(.ignore) @State private var plot = Plot()
    @Init(.ignore) @State private var picture: Picture? = nil

    @Init(.public, label: "_") private let data: ChartData<Position>
    @Init(.public) private let positions: ChartDimension<Position>
    @Init(.public) private let values: ChartDimension<Double>
    @Init(.public, default: nil) private let series: LocalizedStringResource?
    @Init(.public, default: SeriesPlotStyle.line()) private let style: SeriesPlotStyle
    @Init(.public, default: []) private let guides: [ChartGuide<Position>]
    @Init(.public, default: nil) private let layers: ChartLayers?
    @Init(.public, default: ChartScale<Position.PrimitivePlottable>()) private let positionScale: ChartScale<Position.PrimitivePlottable>
    @Init(.public, default: ChartScale<Double>()) private let valueScale: ChartScale<Double>
    @Init(.public, default: nil) private let positionDomain: ClosedRange<Position.PrimitivePlottable>?
    @Init(.public, default: nil) private let valueDomain: ClosedRange<Double>?
    @Init(.public, default: nil) private let selection: Binding<Position?>?
    @Init(.public, default: nil) private let scroll: Binding<Position.PrimitivePlottable>?
    @Init(.public, default: MetalSurfaceConfiguration()) private let configuration: MetalSurfaceConfiguration
    @Init(.public, default: nil) private let device: (any MTLDevice)?

    private var selected: Binding<Position.PrimitivePlottable?> { selection?.chartPosition(reading: { $0.primitivePlottable }, storing: { Position(primitivePlottable: $0) }) ?? $pinned }

    private var seriesTitle: LocalizedStringResource { series ?? LocalizedStringResource("Series", bundle: .module) }
    private var target: (any MTLDevice)? { device ?? renderer?.device }

    // --- [PRESENTATION]

    public var body: some View {
        if data.positions.isEmpty {
            empty
        } else {
            let (plotted, axes) = data.projected(for: style, positions: positionScale, values: valueScale, within: positionDomain)
            Group {
                if plotted.positions.isEmpty {
                    empty
                } else {
                    let shown = style.layout.line?.spacing == nil || plotted.origin == nil ? plotted : plotted.relative(to: lead?.key ?? plotted.origin)
                    let screen = shown.origin == plotted.origin ? axes : shown.axes(for: style, positions: positionScale, values: valueScale)
                    chart(of: shown, axes: screen)
                }
            }.chartExport(description?.title ?? values.title, table: table) { if plotted.positions.isEmpty { empty } else { picture(of: plotted, axes: axes) } }
        }
    }

    private var empty: some View { chartStyle.empty(symbol: "chart.xyaxis.line") }

    private var table: @Sendable () -> [[String]] {
        let locale = locale
        let titles = (positions.title.resolved(in: locale), seriesTitle.resolved(in: locale), values.title.resolved(in: locale))
        return { [data] in data.table(positions: titles.0, series: titles.1, values: titles.2, includingGaps: true, locale: locale) }
    }

    private func chart(of data: ChartData<Position>, axes: ChartAxes) -> some View {
        let domain = data.offsetRange(of: positionDomain, along: style.layout.position, on: axes.position)
        let viewport = style.layout.line?.spacing != nil && plot.origin == data.origin && plot.projection == axes.position.projection ? plot.visible : nil
        let visible = viewport.map { window in domain.map { window.clamped(to: $0) } ?? window } ?? domain
        let cached = picture?.input
        let reusable =
            axes.isLinear && cached?.size == plot.size && cached?.visible == visible && cached?.scale == displayScale && cached?.drawing.style == style && cached?.drawing.settings == chartStyle.marks
            && cached?.data == data
        let (marks, bounds) = marks(of: data, on: axes, in: visible, size: plot.size, scale: displayScale, scrolling: true, reusing: reusable ? cached?.drawing.rows : nil)
        let readings = SeriesReadings(
            data, positions: positions, values: values, style: style, domain: domain == nil ? nil : positionDomain, calendar: calendar, visible: plot.frames?.interval(on: style.layout.position),
            direction: direction, rows: marks.rows)
        let margin = margin(within: bounds)
        let drawable = layers == nil && axes.isLinear && isDrawable(marks.rows)
        let input: Input? =
            drawable && plot.bounds == bounds && plot.origin == data.origin
            ? plot.frame.map { frame in
                Input(
                    data: data, size: plot.size, visible: visible, drawing: marks.drawing(on: frame, over: plot.size, widenedBy: margin, palette: palette), configuration: configuration,
                    device: target.map(ObjectIdentifier.init), direction: direction, scale: displayScale)
            } : nil
        let current = picture.flatMap { $0.input == input ? $0 : nil }
        let graph = ChartAudioGraph(data: data, positions: positions, values: values, style: style, axes: axes, ranges: ranges(in: bounds))
        let part: SeriesMarks<Position>.Part = current?.isPresented == true ? .captions : .drawn
        let move = movement(on: data)
        let screen = presented(ChartLayers.chart(layers) { marks.content(part) }, of: data, axes: axes, within: bounds, onScroll: move)
        let accessible = screen.accessibilityRepresentation { presented(ChartLayers.chart(layers) { marks.content(.printed) }, of: data, axes: axes, within: bounds).modifier(graph) }
        let inspected = accessible.chartInspection(
            readings, selection: selected,
            drawing: { proxy, frames in
                measurement(of: data, axes: axes, within: bounds, on: proxy, frames: frames, move: move)
                if let current, let frames { surface(current, of: marks, on: data, axes: axes, within: bounds, in: frames, margin: margin) }
            })
        let pin = selected.wrappedValue.flatMap { key in bounds.length != nil && plot.frames != nil && readings.positions.contains(key) ? key : nil }
        return inspected.task(id: input) {
            switch input {
            case let input?: await prepare(input)
            case nil where !drawable && picture != nil: picture = nil
            case nil: ()
            }
        }.onDisappear { (plot, picture) = (Plot(), nil) }.onChange(of: pin, initial: true) { _, position in
            let window = plot.origin == data.origin && plot.bounds == bounds && plot.projection == axes.position.projection ? plot.visible : nil
            let place = position.flatMap(data.offset(of:))
            move(Self.revealing(place, on: axes.position, within: bounds, visible: window))
        }
    }

    private func picture(of data: ChartData<Position>, axes: ChartAxes) -> some View {
        let export = chartStyle.export ?? ChartStyle.Export()
        let domain = data.offsetRange(of: positionDomain, along: style.layout.position, on: axes.position)
        let (marks, bounds) = marks(of: data, on: axes, in: domain, size: CGSize(width: export.width, height: export.height), scale: export.scale, scrolling: false)
        return presented(ChartLayers.chart(layers) { marks }, of: data, axes: axes, within: bounds)
    }

    private func marks(
        of data: ChartData<Position>, on axes: ChartAxes, in visible: ClosedRange<Double>?, size: CGSize, scale: CGFloat, scrolling: Bool, reusing cached: SeriesMarks<Position>.Slice? = nil
    ) -> (SeriesMarks<Position>, ChartDomains.Bounds) {
        let settings = chartStyle.marks
        let columns = settings.columns(for: data.series.count, across: size.width * scale)
        let held = (scrolling ? domains?.held : nil).flatMap { bounds in
            let range = ranges(in: bounds)
            return axes.position.admits(range.position.lowerBound) && axes.value.admits(range.value.lowerBound) ? bounds : nil
        }
        let initial = held ?? (axes.isLinear ? nil : bounds(of: data, axes: axes, scrolling: scrolling))
        let range = initial.map(ranges(in:))
        let positionFloor = axes.position.projection == .logarithmic ? range?.position.lowerBound : nil
        let valueFloor = axes.value.projection == .logarithmic ? range?.value.lowerBound : nil
        let rows =
            cached
            ?? SeriesMarks<Position>.Slice(
                data, style: style, visible: visible, columns: columns, size: size, filling: settings.barFillRatio, symbolSize: settings.symbolSize, projection: axes.position.transform,
                positionFloor: positionFloor, valueFloor: valueFloor)
        let text = SeriesText(positions: positions, values: values, domain: data.positions, locale: locale, calendar: calendar, supplied: data.supplied)
        let marks = SeriesMarks(data, text: text, series: seriesTitle, style: style, guides: guides, rows: rows, differentiatesWithoutColor: differentiates, chartStyle: settings, theme: theme)
        return (marks, initial ?? bounds(of: data, axes: axes, scrolling: scrolling, bars: rows.span))
    }

    private func presented(
        _ chart: some View, of data: ChartData<Position>, axes: ChartAxes, within bounds: ChartDomains.Bounds, onScroll: @escaping @MainActor (Double?) -> Void = { _ in }
    ) -> some View {
        let range = ranges(in: bounds)
        let appearance = ChartAppearance(
            for: data, positions: positions, values: values, positionAxis: style.layout.position, positionTicks: axes.position.ticks(in: range.position), valueTicks: axes.value.ticks(in: range.value))
        return scrolling(domained(chart, of: data, axes: axes, within: bounds), over: data, within: bounds, onScroll: onScroll).modifier(appearance)
    }

    // --- [SCALES]

    private func margin(within bounds: ChartDomains.Bounds) -> CGFloat { bounds.length == nil && positionDomain == nil && valueDomain == nil ? chartStyle.marks.margin : 0 }

    private func ranges(in bounds: ChartDomains.Bounds) -> (position: ClosedRange<Double>, value: ClosedRange<Double>) {
        style.layout.position == .vertical ? (bounds.y, bounds.x) : (bounds.x, bounds.y)
    }

    private func bounds(of data: ChartData<Position>, axes: ChartAxes, scrolling: Bool, bars: ClosedRange<Double>? = nil) -> ChartDomains.Bounds {
        let (position, value) = data.ranges(
            on: axes, style: style, positions: positions, values: values, positionDomain: positionDomain, valueDomain: valueDomain, guides: guides, bars: bars, limits: domains?.limits)
        let spacing = scrolling ? style.layout.line?.spacing : nil
        let length = spacing.flatMap { data.scrollLength(in: position, on: axes.position, spacing: $0, width: plot.size.width, limit: chartStyle.maximumScrollWidth) }
        let isLevel = style.layout.position == .vertical
        let leading = length.map { _ in leading(on: data, within: position) }
        return ChartDomains.Bounds(x: isLevel ? value : position, y: isLevel ? position : value, length: length, leading: leading)
    }

    @ContentBuilder private func domained(_ chart: some View, of data: ChartData<Position>, axes: ChartAxes, within bounds: ChartDomains.Bounds) -> some View {
        let domains = ranges(in: bounds)
        let range = PlotDimensionScaleRange.plotDimension(padding: margin(within: bounds) / 2)
        let isInferred = style.layout.usesNativeStack && valueDomain == nil
        let levels = leveled(chart, within: isInferred ? nil : domains.value, over: range, type: axes.value.type)
        let plot = positioned(levels, of: data, within: domains.position, over: range, type: axes.position.type)
        switch (positionDomain, valueDomain) {
        case (nil, nil): plot
        default: plot.chartPlotStyle { $0.clipped() }
        }
    }

    @ContentBuilder private func leveled(_ chart: some View, within domain: ClosedRange<Double>?, over range: PlotDimensionScaleRange, type: ScaleType) -> some View {
        switch (style.layout.position, domain) {
        case (.horizontal, let domain?): chart.chartYScale(domain: domain, range: range, type: type)
        case (.vertical, let domain?): chart.chartXScale(domain: domain, range: range, type: type)
        case (.horizontal, nil): chart.chartYScale(range: range, type: type)
        case (.vertical, nil): chart.chartXScale(range: range, type: type)
        }
    }

    @ContentBuilder private func positioned(_ chart: some View, of data: ChartData<Position>, within domain: ClosedRange<Double>, over range: PlotDimensionScaleRange, type: ScaleType) -> some View {
        switch (style.layout.position, ChartData<Position>.isCategorical, ChartData<Position>.isDated) {
        case (.vertical, false, _): chart.chartYScale(domain: data.supplied.indices.reversed().map(ChartBand.init), range: range)
        case (.vertical, true, _): chart.chartYScale(domain: Array(data.supplied.reversed()), range: range)
        case (.horizontal, true, _): chart.chartXScale(domain: data.supplied.elements, range: range)
        case (.horizontal, false, true):
            chart.chartXScale(domain: Date(timeIntervalSinceReferenceDate: domain.lowerBound)...Date(timeIntervalSinceReferenceDate: domain.upperBound), range: range, type: .date)
        case (.horizontal, false, false): chart.chartXScale(domain: domain, range: range, type: type)
        }
    }

    // --- [SCREEN]

    private func isDrawable(_ rows: SeriesMarks<Position>.Slice) -> Bool {
        switch style {
        case .bars: !style.layout.usesNativeStack
        case .points: rows.points.count > max(0, chartStyle.marks.maximumVisibleMarks ?? chartStyle.marks.defaultMarkBudget)
        case .line: data.isOrdered
        }
    }

    private func prepare(_ input: Input) async {
        do throws(RenderingError) {
            let device: any MTLDevice =
                switch target {
                case let device?: device
                case nil: try Renderer.shared.device
                }
            let previous = picture.flatMap { $0.device === device ? $0.columns : nil } ?? []
            let made = try await input.drawing.prepared(on: device, reusing: previous)
            try RenderingError.checkCancellation()
            picture = made.layers.isEmpty ? nil : Picture(input: input, columns: made.columns, device: device, layers: made.layers)
        } catch where Task.isCancelled { return } catch {
            picture = nil
            failures?.found([error])
        }
    }

    private func present(_ result: Result<Void, RenderingError>?, of id: UUID) {
        let presented = result?.success != nil
        switch picture {
        case let current? where current.id == id && current.isPresented != presented: withTransaction(\.animation, nil) { picture?.isPresented = presented }
        default: ()
        }
    }

    private func measurement(
        of data: ChartData<Position>, axes: ChartAxes, within bounds: ChartDomains.Bounds, on proxy: ChartProxy, frames: ChartPlotFrames?, move: @escaping @MainActor (Double?) -> Void
    ) -> some View {
        let measured =
            frames.map { frames in
                let frame = axes.isLinear ? frame(of: data, in: frames, on: proxy) : nil
                let visible = bounds.length.flatMap { _ in [frames.visible.minX, frames.visible.maxX].compactMap { x in data.offset(atX: x, in: proxy) }.filter(axes.position.admits).extent }
                return Plot(
                    frames: frames, mapping: domains.map { _ in ChartDomains.Mapping(proxy, in: frames) }, bounds: bounds, frame: frame, origin: data.origin, projection: axes.position.projection,
                    visible: visible)
            } ?? Plot()
        return Color.clear.onChange(of: measured, initial: true) {
            $plot.commit(measured)
            domains?.measure(measured.mapping, bounds: bounds) { value in move(Self.revealing(value, on: axes.position, within: bounds, visible: measured.visible)) }
        }.onDisappear { domains?.measure(nil, bounds: bounds) { _ in } }
    }

    private func frame(of data: ChartData<Position>, in frames: ChartPlotFrames, on proxy: ChartProxy) -> ChartFrame? {
        let (axis, shown) = (style.layout.position, frames.visible)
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
                let pixels = Double(abs(extent[1] - extent[0]) * displayScale)
                return axis.share(of: middle).flatMap { abs($0 - 0.5) * pixels < 0.5 ? axis : nil }
            case .some, nil: return nil
            }
        }
        let (location, magnitude) = axis.oriented(across, up)
        let positions = scale(location, place)
        let values = scale(magnitude) { point in proxy.value(at: point, on: axis.dimensions.cross, as: Double.self) }
        let (x, y) = axis.oriented(positions, values)
        return x.flatMap { x in y.map { ChartFrame(across: x, up: $0) } }
    }

    private func surface(
        _ picture: Picture, of marks: SeriesMarks<Position>, on data: ChartData<Position>, axes: ChartAxes, within bounds: ChartDomains.Bounds, in frames: ChartPlotFrames, margin: CGFloat
    ) -> some View {
        let (ids, plot, shown) = (data.series.map(\.id), frames.plot, frames.visible.insetBy(dx: -margin, dy: -margin))
        let colors = palette.chartColors(for: ids, overrides: data.statedColors)
        func printed() -> some View {
            domained(Chart { marks.content(.printed) }, of: data, axes: axes, within: bounds).chartForegroundStyleScale(domain: ids.map(ChartBand.init), range: colors).chartXAxis(.hidden).chartYAxis(
                .hidden
            ).chartLegend(.hidden).frame(width: plot.width, height: plot.height).position(x: plot.width / 2 - shown.minX, y: plot.height / 2 - shown.minY).frame(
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

    private var lead: (key: Position.PrimitivePlottable, rest: Double)? {
        let stated = scroll?.wrappedValue
        return stated == nil || scrolled?.key == stated ? scrolled : stated.map { ($0, 0) }
    }

    private func leading(on data: ChartData<Position>, within range: ClosedRange<Double>) -> Double {
        let start = lead.flatMap { lead in data.offset(of: lead.key).map { $0 + lead.rest } }
        return start.flatMap { range.contains($0) ? $0 : nil } ?? (ChartData<Position>.isCategorical ? 0 : range.lowerBound)
    }

    @ContentBuilder private func scrolling(_ chart: some View, over data: ChartData<Position>, within bounds: ChartDomains.Bounds, onScroll: @escaping @MainActor (Double?) -> Void) -> some View {
        switch (bounds.length, bounds.leading) {
        case (let length?, let leading?):
            let scrollable = chart.chartScrollableAxes(.horizontal).chartXVisibleDomain(length: length)
            switch (ChartData<Position>.isNumeric, data.position(at: leading)) {
            case (true, _): scrollable.chartScrollPosition(x: Binding(get: { leading }, set: { place in onScroll(place) }))
            case (false, let key?): scrollable.chartScrollPosition(x: Binding(get: { key }, set: { key in onScroll(data.offset(of: key)) }))
            case (false, nil): chart
            }
        default: chart
        }
    }

    private func movement(on data: ChartData<Position>) -> @MainActor (Double?) -> Void {
        { [weak domains, plot = $plot, scrolled = $scrolled, scroll] place in
            let key = place.flatMap(data.position(at:))
            switch (place, key, key.flatMap(data.offset(of:))) {
            case (let place?, let key?, let start?) where domains?.held == nil && plot.wrappedValue.frames != nil:
                let rest = place - start
                switch scrolled.wrappedValue {
                case (key, rest)?: break
                default: scrolled.wrappedValue = (key, rest)
                }
                scroll?.commit(key)
            default: ()
            }
        }
    }

    private static func revealing(_ place: Double?, on scale: ChartScale<Double>, within bounds: ChartDomains.Bounds, visible: ClosedRange<Double>?) -> Double? {
        switch (place, bounds.leading, bounds.length) {
        case (let place?, let leading?, let length?) where ChartData<Position>.isCategorical:
            place < leading ? place : place + 1 > leading + length ? min(place, (place + 1 - length).rounded(.up)) : nil
        case (let place?, let leading?, let length?): scale.leading(for: place, after: leading, length: length, visible: visible, within: bounds.x)
        default: nil
        }
    }
}

public struct SeriesReadings<Position: Plottable & Sendable>: ChartReadings, Sendable where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private let data: ChartData<Position>
    private let dimensions: (positions: ChartDimension<Position>, values: ChartDimension<Double>)
    private let style: SeriesPlotStyle
    private let calendar: Calendar
    public let positions: OrderedSet<Position.PrimitivePlottable>
    private let segments: [Position.PrimitivePlottable: [SeriesMarks<Position>.Mark]]
    private let visible: ClosedRange<CGFloat>?
    private let direction: LayoutDirection

    public init(
        _ data: ChartData<Position>, positions: ChartDimension<Position>, values: ChartDimension<Double>, style: SeriesPlotStyle = .line(),
        positionScale: ChartScale<Position.PrimitivePlottable> = .init(), valueScale: ChartScale<Double> = .init(), positionDomain: ClosedRange<Position.PrimitivePlottable>? = nil,
        calendar: Calendar = .autoupdatingCurrent
    ) {
        let (plotted, axes) = data.projected(for: style, positions: positionScale, values: valueScale, within: positionDomain)
        let domain = plotted.offsetRange(of: positionDomain, along: style.layout.position, on: axes.position)
        self.init(plotted, positions: positions, values: values, style: style, domain: domain == nil ? nil : positionDomain, calendar: calendar)
    }

    init(
        _ data: ChartData<Position>, positions: ChartDimension<Position>, values: ChartDimension<Double>, style: SeriesPlotStyle, domain: ClosedRange<Position.PrimitivePlottable>?, calendar: Calendar,
        visible: ClosedRange<CGFloat>? = nil, direction: LayoutDirection = .leftToRight, rows: SeriesMarks<Position>.Slice? = nil
    ) {
        (self.data, dimensions, self.style, self.calendar) = (data, (positions, values), style, calendar)
        let ordered = style.layout.position == .vertical ? data.supplied : data.positions
        self.positions =
            domain.map { range in
                let first = ordered.partitioningIndex { $0 >= range.lowerBound }
                let end = ordered[first...].partitioningIndex { $0 > range.upperBound }
                return first == ordered.startIndex && end == ordered.endIndex ? ordered : OrderedSet(ordered[first..<end])
            } ?? ordered
        (self.visible, self.direction, segments) = (visible, direction, rows?.segments ?? [:])
    }

    public var axes: Axis.Set { style.layout.position.dimensions.axes }

    public func position(at point: CGPoint, in proxy: ChartProxy) -> Position.PrimitivePlottable? {
        let axis = style.layout.position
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
        let axis = style.layout.position
        let window: ClosedRange<CGFloat> = visible ?? -CGFloat.infinity...CGFloat.infinity
        func extent(of key: Position.PrimitivePlottable) -> ClosedRange<CGFloat>? {
            let bars = style.layout.usesNativeStack ? nil : segments[key]
            switch bars {
            case let bars?:
                let spans = bars.compactMap { bar in data.interval(of: bar, on: axis, direction: direction, in: proxy) }.filter { window.overlaps($0) }
                return spans.flatMap { [$0.lowerBound, $0.upperBound] }.extent
            case nil where data.isBanded(on: axis): return data.interval(of: key, on: axis, in: proxy)
            case nil: return data.coordinate(of: key, in: proxy).flatMap { place in place.isFinite ? place...place : nil }
            }
        }
        return (positions.contains(position) ? extent(of: position) : nil).flatMap { ends in
            let shown = ends.clamped(to: window)
            let center = shown.lowerBound / 2 + shown.upperBound / 2
            return window.overlaps(ends) && center.isFinite ? center : nil
        }
    }

    private func sources(at position: Position.PrimitivePlottable) -> [ChartData<Position>.Reading]? { positions.contains(position) ? data.readings[position] : nil }

    public func reading(of position: Position.PrimitivePlottable, in locale: Locale) -> ChartReading? {
        sources(at: position).map { bucket in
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
            sources(at: position)?.compactMap { source in
                let item = data.series[source.series]
                return item.occurrences[source.ordinal].value.flatMap { proxy.position(forY: $0) }.flatMap { coordinate in
                    proxy.foregroundStyle(for: ChartBand(item.id)).map { style in (coordinate: coordinate, style: style) }
                }
            } ?? []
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
