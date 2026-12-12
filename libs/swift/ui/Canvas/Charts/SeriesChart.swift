internal import Accessibility
internal import Algorithms
internal import Interface
public import Charts
public import Foundation
internal import OrderedCollections
public import SwiftUI

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable {
    // --- [DATA]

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
    private let colors: [String: Color]
    private let selection: Binding<Position?>?
    private let scroll: Binding<Position.PrimitivePlottable>?
    private let positionFormat: (@MainActor (Position) -> Text)?
    private let valueFormat: (@MainActor (Double) -> Text)?

    // --- [VIEWPORT]

    @State private var scrollPosition: Position.PrimitivePlottable?
    @State private var visiblePositions: Range<Int>?
    @State private var plotFrames: ChartPlotFrames?
    @State private var plotAxis: SeriesChartModel<Position>.PlotAxis?

    // --- [SELECTION]

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.locale) private var locale
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiate
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.pixelLength) private var pixelLength
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @State private var pinned: Position.PrimitivePlottable?
    @State private var hovered: Position.PrimitivePlottable?

    public init(
        _ series: [ChartSeries<Position>], positionLabel: LocalizedStringResource, valueLabel: LocalizedStringResource, style: SeriesPlotStyle = .line(), seriesLabel: LocalizedStringResource? = nil,
        baseline: Double? = nil, domainGuides: [Position] = [], valueGuides: [Double] = [], showsAxes: Bool = true, showsExtrema: Bool = false, showsHover: Bool = true, showsLegend: Bool? = nil,
        maximumVisibleMarks: Int? = nil, colors: [String: Color] = [:], selection: Binding<Position?>? = nil, scroll: Binding<Position.PrimitivePlottable>? = nil,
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

    private var inspectedPosition: Position.PrimitivePlottable? {
        let pin = selectedPosition.flatMap { model.readings[$0] == nil ? nil : $0 }
        return isEnabled ? pin ?? (showsHover && !suppressesPointerHover ? hovered : nil) : nil
    }

    // --- [VIEW]

    public var body: some View {
        switch model.observations {
        case []: ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.xyaxis.line")
        default:
            let spoken = selectedPosition.flatMap { position in
                model.readings[position].map { values in values.reduce(inspectionHeading(position)) { summary, observation in Text("\(summary); \(inspectionReading(observation))", bundle: .module) } }
            }
            selectableChart.chartOverlay { proxy in
                ChartPlotHoverOverlay(
                    proxy: proxy, isInteractive: showsHover, revision: model.observations, onFramesChange: { frames in updatePlotFrames(frames, using: proxy) },
                    onHover: { point, frames in hovered = point.flatMap { point in frames.flatMap { nearestPosition(at: point, in: $0, using: proxy) } } }
                ).onChange(of: model.lineViewport?.positions) { updatePlotFrames(plotFrames, using: proxy) }
            }.focusable(isEnabled).accessibilityValue(spoken ?? Text(verbatim: ""), isEnabled: spoken != nil).onKeyPress(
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

    private var appearance: ChartAppearance {
        let labels = (showsLegend ?? (model.seriesCount > 1)) ? model.labels : [:]
        let domainLabel: @MainActor (AxisValue) -> Text? = { tick in tick.as(Position.PrimitivePlottable.self).flatMap(Position.init(primitivePlottable:)).flatMap { positionFormat?($0) } }
        let measureLabel: @MainActor (AxisValue) -> Text? = { tick in tick.as(Double.self).flatMap { valueFormat?($0) } }
        return ChartAppearance(
            series: model.names, overrides: colors, showsAxes: showsAxes, labels: labels, xLabel: model.verticalDomain ? measureLabel : domainLabel,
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

    @ViewBuilder private func selecting(_ position: Binding<Position.PrimitivePlottable?>, along axis: Axis) -> some View {
        switch axis {
        case .vertical: scaledChart.chartYSelection(value: position)
        case .horizontal: scaledChart.chartXSelection(value: position)
        }
    }

    @ViewBuilder private var scaledChart: some View {
        switch (model.scrollDomain, visibleStart) {
        case let (domain?, start?):
            let length = visibleLength
            domainChart.chartScrollableAxes(length == nil ? [] : .horizontal).chartXVisibleDomain(length: length ?? domain.span).chartScrollPosition(
                x: Binding(get: { visibleStart ?? start }, set: { setScroll($0) }))
        default: domainChart
        }
    }

    @ViewBuilder private var domainChart: some View {
        let range: PlotDimensionScaleRange = model.scrollDomain == nil ? .plotDimension : .plotDimension(padding: 0)
        switch (model.verticalDomain, SeriesChartModel<Position>.isCategorical, model.extent) {
        case (true, _, _): plot.chartYScale(domain: Array(model.categories.reversed()), type: .category)
        case (false, true, _): plot.chartXScale(domain: model.categories.elements, range: range)
        case (false, false, let extent?): plot.chartXScale(domain: extent, range: range)
        case (false, false, nil): plot
        }
    }

    @ViewBuilder private var plot: some View {
        switch (style, model.lineViewport) {
        case let (.line(interpolation, _, _), viewport?):
            let positions = visibleLength == nil ? nil : visiblePositions
            let marks = model.lineMarks(
                viewport, visible: positions, containerWidth: plotFrames?.container.width ?? 0, pixelLength: pixelLength, preservesTangents: interpolation != nil, maximumMarks: maximumVisibleMarks)
            let lower = min(viewport.values.lowerBound, valueGuides.min() ?? viewport.values.lowerBound)
            let upper = max(viewport.values.upperBound, valueGuides.max() ?? viewport.values.upperBound)
            chart(marks).chartYScale(domain: .automatic(dataType: Double.self) { (domain: inout [Double]) in domain = [lower, upper] }).accessibilityChartDescriptor(
                SeriesChartAccessibility(model: model, positionTitle: positionTitle, valueTitle: valueTitle, locale: locale, values: lower...upper, layoutDirection: layoutDirection))
        default: chart(nil)
        }
    }

    @ChartContentBuilder private func linePlot(_ lines: [SeriesChartModel<Position>.Observation], interpolation: InterpolationMethod) -> some ChartContent {
        let x: PlottableProjection<SeriesChartModel<Position>.Observation, Position.PrimitivePlottable> = .value(positionLabel, \.position)
        let y: PlottableProjection<SeriesChartModel<Position>.Observation, Double> = .value(valueLabel, \.value)
        let run: PlottableProjection<SeriesChartModel<Position>.Observation, Int> = .value(Text("Run", bundle: .module), \.run)
        let series: PlottableProjection<SeriesChartModel<Position>.Observation, String> = .value(seriesLabel, \.series)
        let plot = LinePlot(lines, x: x, y: y, series: run)
        if differentiate { plot.lineStyle(by: series).foregroundStyle(by: series).interpolationMethod(interpolation) } else { plot.foregroundStyle(by: series).interpolationMethod(interpolation) }
    }

    private func chart(_ visible: SeriesChartModel<Position>.LineMarks?) -> some View {
        let x: PlottableProjection<SeriesChartModel<Position>.Observation, Position.PrimitivePlottable> = .value(positionLabel, \.position)
        let y: PlottableProjection<SeriesChartModel<Position>.Observation, Double> = .value(valueLabel, \.value)
        let series: PlottableProjection<SeriesChartModel<Position>.Observation, String> = .value(seriesLabel, \.series)
        let dash = StrokeStyle(dash: [theme.spacing.xxs, theme.spacing.xxs])
        return Chart {
            ForEach(domainGuides, id: \.self) { guide in
                let position = PlottableValue.value(positionLabel, guide)
                (model.verticalDomain ? RuleMark(y: position) : RuleMark(x: position)).foregroundStyle(theme.colors.secondary).lineStyle(dash).accessibilityHidden(true)
            }
            ForEach(valueGuides, id: \.self) { guide in
                let position = PlottableValue.value(valueLabel, guide)
                (model.verticalDomain ? RuleMark(x: position) : RuleMark(y: position)).foregroundStyle(theme.colors.secondary).lineStyle(dash).accessibilityHidden(true)
            }
            switch style {
            case .groupedBars, .stackedBars, .horizontalBars:
                let bars = (model.verticalDomain ? BarPlot(model.observations, x: y, y: x) : BarPlot(model.observations, x: x, y: y)).foregroundStyle(by: series)
                switch style {
                case .groupedBars, .horizontalBars(false): bars.position(by: series, axis: model.verticalDomain ? .vertical : .horizontal)
                case .stackedBars, .horizontalBars(true), .line: bars
                }
            case .line(let interpolation, let area, _):
                let runLabel = Text("Run", bundle: .module)
                let run: PlottableProjection<SeriesChartModel<Position>.Observation, Int> = .value(runLabel, \.run)
                let lines = visible?.lines ?? model.observations
                let areaReadings = area ? lines : nil
                areaReadings.map { readings in
                    AreaPlot(readings, x: x, y: y, series: run, stacking: .unstacked).foregroundStyle(by: series).interpolationMethod(interpolation ?? .linear).opacity(0.2).accessibilityHidden(true)
                }
                LinePlot(visible?.gaps ?? model.gaps, x: .value(positionLabel, \.position), y: .value(valueLabel, \.value), series: .value(runLabel, \.run)).interpolationMethod(.linear)
                    .foregroundStyle(theme.colors.secondary).lineStyle(dash).accessibilityHidden(true)
                linePlot(lines, interpolation: interpolation ?? .linear)
                PointPlot(visible?.points ?? model.points, x: x, y: y).foregroundStyle(by: series).accessibilityHidden(true)
            }
            switch inspectedPosition.flatMap({ position in model.readings[position].map { (position, $0) } }) {
            case let (inspected, values)?:
                let position = PlottableValue.value(positionLabel, inspected)
                (model.verticalDomain ? RuleMark(y: position) : RuleMark(x: position)).foregroundStyle(theme.colors.secondary).annotation(
                    position: model.verticalDomain ? .trailing : .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))
                ) { ChartInspectionCallout(heading: inspectionHeading(inspected)) { ForEach(values.enumerated(), id: \.offset) { _, observation in inspectionReading(observation) } } }
                .accessibilityHidden(true)
            case nil: ChartContentBuilder.buildBlock()
            }
        }
    }

    // --- [PROJECTION]

    private func updatePlotFrames(_ frames: ChartPlotFrames?, using proxy: ChartProxy) {
        plotFrames = frames
        let positions = model.lineViewport?.positions
        let first = positions?.first.flatMap { proxy.position(forX: $0) }
        let last = positions?.last.flatMap { proxy.position(forX: $0) }
        plotAxis =
            switch (first, last) {
            case let (first?, last?) where first.isFinite && last.isFinite: .init(first: first, last: last)
            default: nil
            }
        visiblePositions = frames.flatMap { visiblePositions(in: $0, using: proxy) }
    }

    private func visiblePositions(in frames: ChartPlotFrames, using proxy: ChartProxy) -> Range<Int>? {
        let positions = model.lineViewport?.positions
        switch (positions, plotAxis) {
        case let (positions?, axis?) where visibleLength != nil && frames.plot.width > frames.container.width && frames.container.width > 0 && axis.first != axis.last:
            let direction: CGFloat = axis.first < axis.last ? 1 : -1
            let start = direction * frames.plotPoint(at: .zero).x
            let end = direction * frames.plotPoint(at: CGPoint(x: frames.container.width, y: 0)).x
            let low = min(start, end)
            let high = max(start, end)
            let lower = positions.partitioningIndex { position in proxy.position(forX: position).map { $0 * direction >= low } ?? false }
            let upper = positions[lower...].partitioningIndex { position in proxy.position(forX: position).map { $0 * direction > high } ?? false }
            return lower..<upper
        default: return nil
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

    private func nearestPosition(to coordinate: CGFloat, within viewport: ClosedRange<CGFloat>, using proxy: ChartProxy) -> Position.PrimitivePlottable? {
        switch model.categories {
        case let categories where !categories.isEmpty:
            let category = model.verticalDomain ? proxy.value(atY: coordinate, as: Position.PrimitivePlottable.self) : proxy.value(atX: coordinate, as: Position.PrimitivePlottable.self)
            return category.flatMap { position in
                let center = model.verticalDomain ? proxy.position(forY: position) : proxy.position(forX: position)
                return model.readings[position] != nil && center.map(viewport.contains) == true ? position : nil
            }
        default:
            let positions = model.readings.keys
            let leading = positions.first.flatMap { proxy.position(forX: $0) }
            let trailing = positions.last.flatMap { proxy.position(forX: $0) }
            switch (leading, trailing) {
            case let (leading?, trailing?) where leading.isFinite && trailing.isFinite:
                let index = positions.partitioningIndex { position in
                    proxy.position(forX: position).map { candidate in leading <= trailing ? candidate >= coordinate : candidate <= coordinate } ?? false
                }
                let choices = positions[max(positions.startIndex, index - 1)..<min(positions.endIndex, index + 1)]
                return choices.lazy.compactMap { position -> (position: Position.PrimitivePlottable, distance: CGFloat)? in
                    proxy.position(forX: position).flatMap { candidate in viewport.contains(candidate) ? (position, abs(candidate - coordinate)) : nil }
                }.min { lhs, rhs in lhs.distance < rhs.distance }?.position
            default: return nil
            }
        }
    }

    private func nearestPosition(at local: CGPoint, in frames: ChartPlotFrames, using proxy: ChartProxy) -> Position.PrimitivePlottable? {
        let point = frames.plotPoint(at: local)
        let origin = frames.plotPoint(at: .zero)
        let viewport = model.verticalDomain ? origin.y...(origin.y + frames.container.height) : origin.x...(origin.x + frames.container.width)
        return nearestPosition(to: model.verticalDomain ? point.y : point.x, within: viewport, using: proxy)
    }

    private func nearestPosition(to raw: Position.PrimitivePlottable) -> Position.PrimitivePlottable? {
        let keys = model.readings.keys
        switch model.readings[raw] {
        case .some: return raw
        case nil where model.categories.isEmpty:
            let index = keys.partitioningIndex { $0 >= raw }
            return keys[max(keys.startIndex, index - 1)..<min(keys.endIndex, index + 1)].compactMap { candidate in
                SeriesChartModel<Position>.distance(from: raw, to: candidate).map { (position: candidate, distance: abs($0)) }
            }.min { first, second in first.distance < second.distance }?.position
        case nil: return nil
        }
    }

    private func navigate(_ press: KeyPress) -> KeyPress.Result {
        let keys = model.readings.keys
        switch press.modifiers {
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
        let keys = model.readings.keys
        let index =
            (selectedPosition ?? hovered).flatMap(model.readings.index(forKey:)).map { index in min(keys.endIndex - 1, max(keys.startIndex, index + (forward ? 1 : -1))) }
            ?? (forward ? keys.startIndex : keys.endIndex - 1)
        select(keys.indices.contains(index) ? keys[index] : nil)
    }

    private func select(_ position: Position.PrimitivePlottable?) {
        switch selection {
        case let external?: external.wrappedValue = position.flatMap(Position.init(primitivePlottable:))
        case nil: pinned = position
        }
        switch (position, visibleLength, visibleStart) {
        case let (position?, length?, start?):
            let offset: Double? =
                switch (model.categories.firstIndex(of: start), model.categories.firstIndex(of: position)) {
                case let (leading?, target?): Double(target - leading) + 0.5
                default: SeriesChartModel<Position>.distance(from: start, to: position)
                }
            switch offset {
            case let offset? where !(0...length).contains(offset): setScroll(position)
            default: break
            }
        default: break
        }
    }

    private func setScroll(_ position: Position.PrimitivePlottable) {
        switch scroll {
        case let external?: external.wrappedValue = position
        case nil: scrollPosition = position
        }
    }
}

private struct SeriesChartAccessibility<Position: Plottable & Sendable>: AXChartDescriptorRepresentable where Position.PrimitivePlottable: Comparable & Hashable {
    let model: SeriesChartModel<Position>
    var positionTitle: LocalizedStringResource
    var valueTitle: LocalizedStringResource
    let locale: Locale
    let values: ClosedRange<Double>
    let layoutDirection: LayoutDirection

    private var positionName: String {
        var title = positionTitle
        title.locale = locale
        return String(localized: title)
    }

    private var valueName: String {
        var title = valueTitle
        title.locale = locale
        return String(localized: title)
    }

    func makeChartDescriptor() -> AXChartDescriptor {
        let yAxis = AXNumericDataAxisDescriptor(title: valueName, range: values, gridlinePositions: []) { $0.formatted(.number.locale(locale)) }
        let positions = model.categories.isEmpty ? model.readings.keys : model.categories
        let descriptor: AXChartDescriptor
        switch (model.categories.isEmpty, positions.first, positions.last) {
        case (true, let start?, let end?) where SeriesChartModel<Position>.distance(from: start, to: end)?.isFinite == true:
            let length = SeriesChartModel<Position>.distance(from: start, to: end) ?? 0
            let xAxis = AXNumericDataAxisDescriptor(title: positionName, range: 0...length, gridlinePositions: []) { value in
                switch start {
                case let date as Date: date.addingTimeInterval(value).formatted(Date.FormatStyle(date: .abbreviated, time: .standard, locale: locale))
                case let number as any BinaryFloatingPoint: (Double(number) + value).formatted(.number.locale(locale))
                case let integer as any BinaryInteger: (Double(integer) + value).formatted(.number.locale(locale))
                default: value.formatted(.number.locale(locale))
                }
            }
            let series = runs { point in SeriesChartModel<Position>.distance(from: start, to: point.position).map { AXDataPoint(x: $0, y: point.value, label: String(describing: point.position)) } }
            descriptor = AXChartDescriptor(title: positionName, xAxis: xAxis, yAxis: yAxis, series: series)
        default:
            let xAxis = AXCategoricalDataAxisDescriptor(title: positionName, categoryOrder: positions.map { String(describing: $0) })
            descriptor = AXChartDescriptor(title: positionName, xAxis: xAxis, yAxis: yAxis, series: runs { AXDataPoint(x: String(describing: $0.position), y: $0.value) })
        }
        descriptor.contentDirection = layoutDirection == .rightToLeft ? .rightToLeft : .leftToRight
        return descriptor
    }

    func updateChartDescriptor(_ descriptor: AXChartDescriptor) {
        let next = makeChartDescriptor()
        descriptor.xAxis = next.xAxis
        descriptor.yAxis = next.yAxis
        descriptor.series = next.series
        descriptor.contentDirection = next.contentDirection
    }

    private func runs(_ point: (SeriesChartModel<Position>.Observation) -> AXDataPoint?) -> [AXDataSeriesDescriptor] {
        model.observations.chunked(on: \.run).compactMap { _, run in run.first.map { first in AXDataSeriesDescriptor(name: first.name, isContinuous: run.count > 1, dataPoints: run.compactMap(point)) }
        }
    }
}
