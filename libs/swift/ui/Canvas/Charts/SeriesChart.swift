internal import Algorithms
public import Charts
public import Foundation
internal import Interface
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable {
    private let model: SeriesChartModel<Position>
    private let style: SeriesPlotStyle
    private let positionLabel: Text
    private let positionTitle: LocalizedStringResource
    private let valueTitle: LocalizedStringResource
    private let valueLabel: Text
    private let seriesLabel: Text
    private let domainGuides: [Position.PrimitivePlottable]
    private let valueGuides: [Double]
    private let showsAxes: Bool
    private let showsHover: Bool
    private let showsLegend: Bool?
    private let maximumVisibleMarks: Int?
    private let colors: [Int: Color]
    private let selection: Binding<Position?>?
    private let scroll: Binding<Position.PrimitivePlottable>?
    private let positionFormat: (@MainActor (Position) -> Text)?
    private let valueFormat: (@MainActor (Double) -> Text)?

    @State private var scrollPosition: Position.PrimitivePlottable?
    @State private var visiblePositions: Range<Int>?
    @State private var plotFrames: ChartPlotFrames?
    @State private var plotAxis: SeriesChartModel<Position>.PlotAxis?

    @Environment(\.calendar) private var calendar
    @Environment(\.chartStyle) private var presentationStyle
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @Environment(\.timeZone) private var timeZone
    @State private var pinned: Position.PrimitivePlottable?
    @State private var hovered: Position.PrimitivePlottable?

    public init(
        _ series: [ChartSeries<Position>], positionLabel: LocalizedStringResource, valueLabel: LocalizedStringResource, style: SeriesPlotStyle = .line(), seriesLabel: LocalizedStringResource? = nil,
        baseline: Double? = nil, domainGuides: [Position] = [], valueGuides: [Double] = [], showsAxes: Bool = true, showsExtrema: Bool = false, showsHover: Bool = true, showsLegend: Bool? = nil,
        maximumVisibleMarks: Int? = nil, colors: [Int: Color] = [:], selection: Binding<Position?>? = nil, scroll: Binding<Position.PrimitivePlottable>? = nil,
        positionFormat: (@MainActor (Position) -> Text)? = nil, valueFormat: (@MainActor (Double) -> Text)? = nil
    ) {
        self.model = SeriesChartModel<Position>(series, style: style, baseline: baseline, showsExtrema: showsExtrema)
        self.style = style
        positionTitle = positionLabel
        valueTitle = valueLabel
        self.positionLabel = Text(positionLabel)
        self.valueLabel = Text(valueLabel)
        self.seriesLabel = seriesLabel.map(Text.init) ?? Text("Series", bundle: .module)
        self.domainGuides = Array(domainGuides.lazy.compactMap { ChartSeries<Position>.Sample($0, nil).position?.primitivePlottable }.uniqued())
        self.valueGuides = Array((valueGuides + [baseline].compactMap(\.self)).filter(\.isFinite).uniqued())
        self.showsAxes = showsAxes
        self.showsHover = showsHover
        self.showsLegend = showsLegend
        self.maximumVisibleMarks = maximumVisibleMarks
        self.colors = colors
        self.selection = selection
        self.scroll = scroll
        self.positionFormat = positionFormat
        self.valueFormat = valueFormat
    }

    private var visibleLength: Double? {
        model.scrollDomain.flatMap { domain in
            let length = (Double(plotFrames?.container.width ?? 0) / domain.minimumWidth) * domain.span
            return length > 0 && length < domain.span ? length : nil
        }
    }

    private var visibleStart: Position.PrimitivePlottable? {
        (scroll?.wrappedValue ?? scrollPosition).flatMap { position in model.extent?.contains(position) ?? model.categories.contains(position) ? position : nil } ?? model.extent?.lowerBound
            ?? model.categories.first
    }

    private var selectedPosition: Position.PrimitivePlottable? {
        switch selection {
        case let external?: external.wrappedValue?.primitivePlottable
        case nil: pinned
        }
    }

    private var inspectedOutcome: ChartProbeOutcome<Position.PrimitivePlottable, [SeriesChartModel<Position>.Observation]>? {
        switch isEnabled {
        case false: return nil
        case true:
            let candidate = selectedPosition ?? (showsHover && !suppressesPointerHover ? hovered : nil)
            return candidate.map { model.probe(at: $0) }
        }
    }

    private var resolvedColorOverrides: [Int: Color] {
        let declared = model.seriesStyles.compactMapValues(\.color)
        let merged = declared.merging(colors) { _, explicit in explicit }
        return Dictionary(uniqueKeysWithValues: merged.map { entry in (entry.key, entry.value) })
    }

    private var zonedCalendar: Calendar {
        var zoned = calendar
        zoned.timeZone = timeZone
        return zoned
    }

    private var isContinuousPlot: Bool {
        switch style {
        case .line: true
        case .bars: false
        }
    }

    // --- [PRESENTATION]

    public var body: some View {
        switch model.observations {
        case []: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.xyaxis.line")
        default:
            let spoken: Text? = selectedPosition.flatMap { position in
                switch model.probe(at: position) {
                case .hit(let pos, let values): values.reduce(inspectionHeading(pos)) { summary, observation in Text("\(summary); \(inspectionReading(observation))", bundle: .module) }
                case .missing(let pos): Text("\(inspectionHeading(pos)); \(Text("Missing", bundle: .module))", bundle: .module)
                case .outOfRange: nil
                }
            }
            let accessibility = model.accessibilityProjection(
                positionTitle: positionTitle, valueTitle: valueTitle, locale: locale, calendar: zonedCalendar, valueGuides: valueGuides, layoutDirection: layoutDirection,
                isContinuous: isContinuousPlot)
            selectableChart.chartOverlay { proxy in
                ZStack {
                    ChartPlotHoverOverlay(
                        proxy: proxy, revision: model.observations, onFramesChange: { frames in updatePlotFrames(frames, using: proxy) },
                        onHover: { point, frames in hovered = point.flatMap { point in frames.flatMap { probePosition(at: point, in: $0, using: proxy) } } }
                    ).onChange(of: model.lineViewport?.positions) { updatePlotFrames(plotFrames, using: proxy) }
                    inspectionOverlay(using: proxy)
                }
            }.spokenChart(accessibility).chartPlotHover(showsHover).focusable(isEnabled).accessibilityValue(spoken ?? Text(verbatim: ""), isEnabled: spoken != nil).onKeyPress(
                keys: model.verticalDomain ? [.upArrow, .downArrow, .home, .end, .escape] : [.leftArrow, .rightArrow, .home, .end, .escape], phases: [.down, .repeat]
            ) { press in navigate(press) }.accessibilityAdjustableAction { direction in
                switch direction {
                case .increment where isEnabled: advance(forward: true)
                case .decrement where isEnabled: advance(forward: false)
                default: break
                }
            }.modifier(appearance)
        }
    }

    private var appearance: ChartAppearance<Int> {
        let labels = (showsLegend ?? (model.labels.count > 1)) ? model.labels : [:]
        let domainLabel: @MainActor (AxisValue) -> Text? = { tick in tick.as(Position.PrimitivePlottable.self).flatMap(Position.init(primitivePlottable:)).flatMap { positionFormat?($0) } }
        let measureLabel: @MainActor (AxisValue) -> Text? = { tick in tick.as(Double.self).flatMap { valueFormat?($0) } }
        return ChartAppearance(
            series: model.labels.keys.elements, overrides: resolvedColorOverrides, showsAxes: showsAxes, labels: labels, xLabel: model.verticalDomain ? measureLabel : domainLabel,
            yLabel: model.verticalDomain ? domainLabel : measureLabel)
    }

    private var selectableChart: some View {
        let binding = Binding(get: { selectedPosition }, set: { value in select(value.flatMap(nearestPosition(to:))) })
        let selected = isEnabled ? binding : .constant(binding.wrappedValue)
        let axis: Axis = model.verticalDomain ? .vertical : .horizontal
        return selecting(selected, along: axis).chartGesture { proxy in
            let project: KeyPath<CGPoint, CGFloat> = axis == .vertical ? \.y : \.x
            let select = axis == .vertical ? proxy.selectYValue(at:) : proxy.selectXValue(at:)
            return SpatialTapGesture().onEnded { tap in select(tap.location[keyPath: project]) }
        }
    }

    @ContentBuilder private func selecting(_ position: Binding<Position.PrimitivePlottable?>, along axis: Axis) -> some View {
        switch axis {
        case .vertical: scaledChart.chartYSelection(value: position)
        case .horizontal: scaledChart.chartXSelection(value: position)
        }
    }

    @ContentBuilder private var scaledChart: some View {
        switch (model.scrollDomain, visibleStart) {
        case (let domain?, let start?):
            let length = visibleLength
            domainChart.chartScrollableAxes(length == nil ? [] : .horizontal).chartXVisibleDomain(length: length ?? domain.span).chartScrollPosition(
                x: Binding(get: { visibleStart ?? start }, set: { setScroll($0) }))
        default: domainChart
        }
    }

    @ContentBuilder private var domainChart: some View {
        let range: PlotDimensionScaleRange = model.scrollDomain == nil ? .plotDimension : .plotDimension(padding: 0)
        switch (model.verticalDomain, SeriesChartModel<Position>.isCategorical, model.extent) {
        case (true, _, _): plot.chartYScale(domain: Array(model.categories.reversed()), type: .category)
        case (false, true, _): plot.chartXScale(domain: model.categories.elements, range: range)
        case (false, false, let extent?): plot.chartXScale(domain: extent, range: range)
        case (false, false, nil): plot
        }
    }

    @ContentBuilder private var plot: some View {
        switch (style, model.lineViewport) {
        case (.line(let interpolation, _, _), let viewport?):
            let positions = visibleLength == nil ? nil : visiblePositions
            let marks = model.lineMarks(
                viewport, visible: positions, axis: plotAxis, containerWidth: plotFrames?.container.width ?? 0, pixelLength: pixelLength, preservesTangents: interpolation != nil,
                maximumMarks: maximumVisibleMarks, defaultBudget: presentationStyle.defaultMarkBudget)
            let lower = min(viewport.values.lowerBound, valueGuides.min() ?? viewport.values.lowerBound)
            let upper = max(viewport.values.upperBound, valueGuides.max() ?? viewport.values.upperBound)
            SeriesChartMarksView(
                model: model, style: style, visible: marks, positionLabel: positionLabel, valueLabel: valueLabel, seriesLabel: seriesLabel, domainGuides: domainGuides, valueGuides: valueGuides,
                differentiate: differentiate, chartStyle: presentationStyle, theme: theme
            ).chartYScale(domain: .automatic(dataType: Double.self) { (domain: inout [Double]) in domain = [lower, upper] })
        default:
            SeriesChartMarksView(
                model: model, style: style, visible: nil, positionLabel: positionLabel, valueLabel: valueLabel, seriesLabel: seriesLabel, domainGuides: domainGuides, valueGuides: valueGuides,
                differentiate: differentiate, chartStyle: presentationStyle, theme: theme)
        }
    }

    // --- [VIEWPORT]

    private func updatePlotFrames(_ frames: ChartPlotFrames?, using proxy: ChartProxy) {
        plotFrames = frames
        let positions = model.lineViewport?.positions
        let first = positions?.first.flatMap { proxy.position(forX: $0) }
        let last = positions?.last.flatMap { proxy.position(forX: $0) }
        plotAxis = frames.flatMap { frames in
            let left = frames.plotPoint(at: .zero).x
            let right = left + frames.container.width
            return switch (first, last) {
            case (let first?, let last?) where first.isFinite && last.isFinite && left.isFinite && right.isFinite && left <= right: .init(first: first, last: last, visible: left...right)
            default: nil
            }
        }
        visiblePositions = frames.flatMap { visiblePositions(in: $0, using: proxy) }
    }

    private func visiblePositions(in frames: ChartPlotFrames, using proxy: ChartProxy) -> Range<Int>? {
        let positions = model.lineViewport?.positions
        switch (positions, plotAxis) {
        case (let positions?, let axis?) where visibleLength != nil && frames.plot.width > frames.container.width && frames.container.width > 0 && axis.first != axis.last:
            let direction: CGFloat = axis.first < axis.last ? 1 : -1
            let start = direction * axis.visible.lowerBound
            let end = direction * axis.visible.upperBound
            let low = min(start, end)
            let high = max(start, end)
            let lower = positions.partitioningIndex { position in proxy.position(forX: position).map { $0 * direction >= low } ?? false }
            let upper = positions[lower...].partitioningIndex { position in proxy.position(forX: position).map { $0 * direction > high } ?? false }
            return lower..<upper
        default: return nil
        }
    }

    private func setScroll(_ position: Position.PrimitivePlottable) {
        switch scroll {
        case let external?: external.wrappedValue = position
        case nil: scrollPosition = position
        }
    }

    // --- [INSPECTION]

    @ContentBuilder private func inspectionOverlay(using proxy: ChartProxy) -> some View {
        switch inspectedOutcome {
        case .hit(let position, let values)?:
            let coordinate = model.verticalDomain ? proxy.position(forY: position) : proxy.position(forX: position)
            ChartInspectionRuleOverlay(axis: model.verticalDomain ? .vertical : .horizontal, plotCoordinate: coordinate, frames: plotFrames) {
                ChartInspectionCallout(heading: inspectionHeading(position)) { ForEach(values.enumerated(), id: \.offset) { _, observation in inspectionReading(observation) } }
            }
        case .missing(let position)?:
            let coordinate = model.verticalDomain ? proxy.position(forY: position) : proxy.position(forX: position)
            ChartInspectionRuleOverlay(axis: model.verticalDomain ? .vertical : .horizontal, plotCoordinate: coordinate, frames: plotFrames) {
                ChartInspectionCallout(heading: inspectionHeading(position)) { Text("Missing", bundle: .module) }
            }
        case .outOfRange?, nil: EmptyView()
        }
    }

    private func inspectionHeading(_ position: Position.PrimitivePlottable) -> Text {
        let label: Text =
            switch position {
            case let date as Date: Text(date, format: Date.FormatStyle(date: .abbreviated, time: .standard))
            case let number as Double: Text(number, format: .number)
            case let number as Float: Text(Double(number), format: .number)
            case let integer as Int: Text(integer, format: .number)
            case let text as String: Text(verbatim: text)
            default: Text(verbatim: String(describing: position))
            }
        let custom = Position(primitivePlottable: position).flatMap { positionFormat?($0) }
        return Text("\(positionLabel): \(custom ?? label)", bundle: .module)
    }

    private func inspectionReading(_ observation: SeriesChartModel<Position>.Observation) -> Text {
        Text("\(Text(verbatim: observation.name)): \((valueFormat?(observation.value) ?? Text(observation.value, format: .number)))", bundle: .module)
    }

    private func probePosition(at local: CGPoint, in frames: ChartPlotFrames, using proxy: ChartProxy) -> Position.PrimitivePlottable? {
        let point = frames.plotPoint(at: local)
        let origin = frames.plotPoint(at: .zero)
        let viewport = model.verticalDomain ? origin.y...(origin.y + frames.container.height) : origin.x...(origin.x + frames.container.width)
        return probePosition(to: model.verticalDomain ? point.y : point.x, within: viewport, using: proxy)
    }

    private func probePosition(to coordinate: CGFloat, within viewport: ClosedRange<CGFloat>, using proxy: ChartProxy) -> Position.PrimitivePlottable? {
        switch model.categories {
        case let categories where !categories.isEmpty:
            let category = model.verticalDomain ? proxy.value(atY: coordinate, as: Position.PrimitivePlottable.self) : proxy.value(atX: coordinate, as: Position.PrimitivePlottable.self)
            return category.flatMap { position in
                let center = model.verticalDomain ? proxy.position(forY: position) : proxy.position(forX: position)
                return model.navigationPositions.contains(position) && center.map(viewport.contains) == true ? position : nil
            }
        default:
            let positions = model.navigationPositions
            let leading = positions.first.flatMap { proxy.position(forX: $0) }
            let trailing = positions.last.flatMap { proxy.position(forX: $0) }
            switch (leading, trailing) {
            case (let leading?, let trailing?) where leading.isFinite && trailing.isFinite && (min(leading, trailing)...max(leading, trailing)).contains(coordinate):
                return model.nearest(in: positions) { position in
                    proxy.position(forX: position).map { candidate in leading <= trailing ? candidate >= coordinate : candidate <= coordinate } ?? false
                } distance: { position in
                    proxy.position(forX: position).flatMap { candidate in viewport.contains(candidate) ? abs(candidate - coordinate) : nil }
                }
            default: return nil
            }
        }
    }

    // --- [SELECTION]

    private func nearestPosition(to raw: Position.PrimitivePlottable) -> Position.PrimitivePlottable? {
        switch model.probe(at: raw) {
        case .hit(let position, _), .missing(let position): position
        case .outOfRange: nil
        }
    }

    private func navigate(_ press: KeyPress) -> KeyPress.Result {
        let keys = model.navigationPositions
        switch press.heldModifiers {
        case [] where isEnabled && !keys.isEmpty:
            switch press.key {
            case .escape: select(nil)
            case .home: select(keys.first)
            case .end: select(keys.last)
            default: advance(forward: model.verticalDomain ? press.key == .downArrow : (press.key == .rightArrow) == (layoutDirection == .leftToRight))
            }
            return .handled
        default: return .ignored
        }
    }

    private func advance(forward: Bool) {
        let keys = model.navigationPositions
        let index =
            (selectedPosition ?? hovered).flatMap(keys.firstIndex(of:)).map { index in min(keys.endIndex - 1, max(keys.startIndex, index + (forward ? 1 : -1))) }
            ?? (forward ? keys.startIndex : keys.endIndex - 1)
        select(keys.indices.contains(index) ? keys[index] : nil)
    }

    private func select(_ position: Position.PrimitivePlottable?) {
        switch selection {
        case let external?: external.wrappedValue = position.flatMap(Position.init(primitivePlottable:))
        case nil: pinned = position
        }
        switch (position, visibleLength, visibleStart) {
        case (let position?, let length?, let start?):
            let offset: Double? =
                switch (model.categories.firstIndex(of: start), model.categories.firstIndex(of: position)) {
                case (let leading?, let target?): Double(target - leading) + 0.5
                default: SeriesChartModel<Position>.distance(from: start, to: position)
                }
            switch offset {
            case let offset? where !(0...length).contains(offset): setScroll(position)
            default: break
            }
        default: break
        }
    }
}

private struct SeriesChartMarksView<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable {
    let model: SeriesChartModel<Position>
    let style: SeriesPlotStyle
    let visible: SeriesChartModel<Position>.LineMarks?
    let positionLabel: Text
    let valueLabel: Text
    let seriesLabel: Text
    let domainGuides: [Position.PrimitivePlottable]
    let valueGuides: [Double]
    let differentiate: Bool
    let chartStyle: ChartStyle
    let theme: Theme

    var body: some View {
        let x: PlottableProjection<SeriesChartModel<Position>.Observation, Position.PrimitivePlottable> = .value(positionLabel, \.position)
        let y: PlottableProjection<SeriesChartModel<Position>.Observation, Double> = .value(valueLabel, \.value)
        let series: PlottableProjection<SeriesChartModel<Position>.Observation, Int> = .value(seriesLabel, \.series)
        let dash = StrokeStyle(lineWidth: chartStyle.guideLineWidth, dash: chartStyle.guideDashPattern ?? [theme.spacing.xxs, theme.spacing.xxs])
        Chart {
            ForEach(domainGuides, id: \.self) { guide in
                let position = PlottableValue.value(positionLabel, guide)
                (model.verticalDomain ? RuleMark(y: position) : RuleMark(x: position)).foregroundStyle(theme.colors.secondary).lineStyle(dash).accessibilityHidden(true)
            }
            ForEach(valueGuides, id: \.self) { guide in
                let position = PlottableValue.value(valueLabel, guide)
                (model.verticalDomain ? RuleMark(x: position) : RuleMark(y: position)).foregroundStyle(theme.colors.secondary).lineStyle(dash).accessibilityHidden(true)
            }
            switch style {
            case .bars(let axis, let stacking):
                let bars = (axis == .horizontal ? BarPlot(model.observations, x: y, y: x, stacking: stacking ?? .unstacked) : BarPlot(model.observations, x: x, y: y, stacking: stacking ?? .unstacked))
                    .foregroundStyle(by: series)
                switch stacking {
                case nil: bars.position(by: series, axis: axis == .horizontal ? .vertical : .horizontal)
                case .some: bars
                }
            case .line(let interpolation, let area, _):
                let runLabel = Text("Run", bundle: .module)
                let run: PlottableProjection<SeriesChartModel<Position>.Observation, Int> = .value(runLabel, \.run)
                let lines = visible?.lines ?? model.observations
                let areaReadings = area ? lines : nil
                areaReadings.map { readings in
                    AreaPlot(readings, x: x, y: y, series: run, stacking: .unstacked).foregroundStyle(by: series).interpolationMethod(interpolation ?? .linear).opacity(chartStyle.areaFillOpacity)
                        .accessibilityHidden(true)
                }
                LinePlot(visible?.gaps ?? model.gaps, x: .value(positionLabel, \.position), y: .value(valueLabel, \.value), series: .value(runLabel, \.run)).interpolationMethod(.linear)
                    .foregroundStyle(theme.colors.secondary).lineStyle(dash).accessibilityHidden(true)
                lineMarks(lines, interpolation: interpolation ?? .linear)
                pointMarks(visible?.points ?? model.points)
            }
        }
    }

    @ChartContentBuilder private func pointMarks(_ points: [SeriesChartModel<Position>.Observation]) -> some ChartContent {
        let x: PlottableProjection<SeriesChartModel<Position>.Observation, Position.PrimitivePlottable> = .value(positionLabel, \.position)
        let y: PlottableProjection<SeriesChartModel<Position>.Observation, Double> = .value(valueLabel, \.value)
        let series: PlottableProjection<SeriesChartModel<Position>.Observation, Int> = .value(seriesLabel, \.series)
        switch model.seriesStyles.values.first(where: { $0.symbol != nil }) {
        case .some:
            let groups = Dictionary(grouping: points, by: \.series)
            ForEach(model.labels.keys.elements, id: \.self) { seriesID in
                let subset = groups[seriesID, default: []]
                let shape = model.seriesStyles[seriesID]?.symbol?.shape ?? .circle
                PointPlot(subset, x: x, y: y).foregroundStyle(by: series).symbol(shape).accessibilityHidden(true)
            }
        case nil: PointPlot(points, x: x, y: y).foregroundStyle(by: series).accessibilityHidden(true)
        }
    }

    @ChartContentBuilder private func lineMarks(_ lines: [SeriesChartModel<Position>.Observation], interpolation: InterpolationMethod) -> some ChartContent {
        let x: PlottableProjection<SeriesChartModel<Position>.Observation, Position.PrimitivePlottable> = .value(positionLabel, \.position)
        let y: PlottableProjection<SeriesChartModel<Position>.Observation, Double> = .value(valueLabel, \.value)
        let run: PlottableProjection<SeriesChartModel<Position>.Observation, Int> = .value(Text("Run", bundle: .module), \.run)
        let series: PlottableProjection<SeriesChartModel<Position>.Observation, Int> = .value(seriesLabel, \.series)
        switch model.seriesStyles.values.first(where: { $0.lineWidth != nil || $0.dash != nil }) {
        case .some:
            let groups = Dictionary(grouping: lines, by: \.series)
            ForEach(model.labels.keys.elements, id: \.self) { seriesID in
                let subset = groups[seriesID, default: []]
                let styleSpec = model.seriesStyles[seriesID]
                let stroke = StrokeStyle(lineWidth: styleSpec?.lineWidth ?? 2, dash: styleSpec?.dash ?? [])
                LinePlot(subset, x: x, y: y, series: run).foregroundStyle(by: series).lineStyle(stroke).interpolationMethod(interpolation)
            }
        case nil:
            let plot = LinePlot(lines, x: x, y: y, series: run).foregroundStyle(by: series)
            switch differentiate {
            case true: plot.lineStyle(by: series).interpolationMethod(interpolation)
            case false: plot.interpolationMethod(interpolation)
            }
        }
    }
}
