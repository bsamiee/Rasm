internal import Algorithms
internal import Appearance
public import Charts
internal import Foundation
internal import OrderedCollections
internal import Pointer
public import SwiftUI

// --- [ERRORS] --------------------------------------------------------------------------

private enum ProjectionError: Error {
    case unavailable
}

// --- [COMPOSITION] ---------------------------------------------------------------------

public struct SeriesChart<Position: Plottable & Sendable>: View where Position.PrimitivePlottable: Comparable & Hashable {
    private typealias Domain = Position.PrimitivePlottable
    private typealias Model = SeriesChartModel<Position>

    private struct PlotFrames: Equatable {
        let plot: CGRect
        let container: CGRect
    }

    private enum Inspection: Equatable {
        case pointer(Domain)
        case keyboard(Domain)
    }

    // --- [DATA]

    private let model: Model
    private let style: SeriesPlotStyle
    private let positionLabel: Text
    private let valueLabel: Text
    private let seriesLabel: Text
    private let baseline: Double?
    private let showsAxes: Bool
    private let showsHover: Bool

    // --- [VIEWPORT]

    @State private var plotWidth: CGFloat = 0
    @State private var scrollPosition: Domain?
    @State private var visiblePositions: Range<Int>?
    @State private var plotFrames: PlotFrames?

    // --- [SELECTION]

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.suppressesPointerHover) private var suppressesPointerHover
    @Environment(\.theme) private var theme
    @FocusState private var isFocused: Bool
    @State private var inspection: Inspection?
    @State private var pointerLocation: CGPoint?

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
        self.model = Model(series, style: style, baseline: baseline, showsExtrema: showsExtrema)
        self.style = style
        self.positionLabel = positionLabel
        self.valueLabel = valueLabel
        self.seriesLabel = seriesLabel ?? Text("Series", bundle: .module)
        self.baseline = baseline.flatMap { value in value.isFinite ? value : nil }
        self.showsAxes = showsAxes
        self.showsHover = showsHover
    }

    private var visibleLength: Double? {
        guard let scrollDomain = model.scrollDomain, Double(plotWidth) < scrollDomain.minimumWidth else { return nil }
        let length = (Double(plotWidth) / scrollDomain.minimumWidth) * scrollDomain.span
        return length > 0 ? length : nil
    }

    private var visibleStart: Domain? {
        if let scrollPosition, model.extent?.contains(scrollPosition) ?? model.categories.contains(scrollPosition) {
            return scrollPosition
        }
        return model.extent?.lowerBound ?? model.categories.first
    }

    private var inspectedPosition: Domain? {
        guard isEnabled else { return nil }
        return switch inspection {
            case .pointer(let position) where showsHover && !suppressesPointerHover, .keyboard(let position) where isFocused: position
            default: nil
        }
    }

    private var keyboardInspectionValue: Text? {
        guard case .keyboard = inspection, let position = inspectedPosition, let values = model.readings[position] else { return nil }
        return values.reduce(inspectionHeading(position)) { summary, observation in
            Text("\(summary); \(inspectionReading(observation))", bundle: .module)
        }
    }

    // --- [VIEW]

    public var body: some View {
        if model.observations.isEmpty {
            ContentUnavailableView(LocalizedStringResource("No Chart Data", bundle: .module), systemImage: "chart.xyaxis.line")
        } else {
            let spokenInspection = keyboardInspectionValue
            scaledChart
                .chartXAxis(showsAxes ? .visible : .hidden)
                .chartYAxis(showsAxes ? .visible : .hidden)
                .chartLegend(model.observations.first?.series != model.observations.last?.series ? .automatic : .hidden)
                .chartOverlay { proxy in
                    if showsHover || model.scrollDomain != nil {
                        overlayProbe(using: proxy)
                    }
                }
                .focusable(isEnabled)
                .focused($isFocused)
                .accessibilityValue(spokenInspection ?? Text(verbatim: ""), isEnabled: spokenInspection != nil)
                .onKeyPress(
                    keys: model.verticalDomain ? [.upArrow, .downArrow, .home, .end] : [.leftArrow, .rightArrow, .home, .end],
                    phases: [.down, .repeat],
                ) { press in
                    navigate(press)
                }
                .onChange(of: showsHover) { _, active in
                    if !active {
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

    private func overlayProbe(using proxy: ChartProxy) -> some View {
        let containerSize = plotFrames?.container.size ?? .zero
        let frameProbe = Color.clear
            .contentShape(Rectangle())
            .frame(width: max(0, containerSize.width), height: max(0, containerSize.height))
            .onContinuousHover { phase in
                if let frames = plotFrames {
                    trackPointer(phase, plot: frames.plot, container: frames.container, using: proxy)
                }
            }
        return
            frameProbe
            .onGeometryChange(for: PlotFrames?.self) { [plotAnchor = proxy.plotFrame, containerAnchor = proxy.plotContainerFrame] geometry in
                plotAnchor.map { anchor in
                    PlotFrames(
                        plot: geometry[anchor],
                        container: geometry[containerAnchor ?? anchor],
                    )
                }
            } action: { frames in
                updatePlotFrames(frames, using: proxy)
            }
            .position(x: plotFrames?.container.midX ?? 0, y: plotFrames?.container.midY ?? 0)
            .allowsHitTesting(isEnabled && showsHover)
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private var scaledChart: some View {
        if let scrollDomain = model.scrollDomain, let start = visibleStart {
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
        let range: PlotDimensionScaleRange = model.scrollDomain == nil ? .plotDimension : .plotDimension(padding: 0)
        if model.verticalDomain {
            plot.chartYScale(domain: Array(model.categories.reversed()), type: .category)
        } else if Model.isCategorical {
            plot.chartXScale(domain: model.categories.elements, range: range)
        } else if let extent = model.extent {
            plot.chartXScale(domain: extent, range: range)
        } else {
            plot
        }
    }

    @ViewBuilder
    private var plot: some View {
        if let lineViewport = model.lineViewport {
            let positions = visibleLength == nil ? nil : visiblePositions
            chart(positions.map { range in visibleMarks(lineViewport, positions: range) })
                .chartYScale(
                    domain: .automatic(dataType: Double.self) { domain in
                        domain = [lineViewport.values.lowerBound, lineViewport.values.upperBound]
                    }
                )
                .chartForegroundStyleScale(domain: lineViewport.names)
                .accessibilityRepresentation {
                    Chart { linePlot(model.observations, interpolation: .linear) }
                }
        } else {
            chart(nil)
        }
    }

    private func linePlot(_ lines: [Model.Observation], interpolation: InterpolationMethod) -> some ChartContent {
        let x: PlottableProjection<Model.Observation, Domain> = .value(positionLabel, \.position)
        let y: PlottableProjection<Model.Observation, Double> = .value(valueLabel, \.value)
        let run: PlottableProjection<Model.Observation, Int> = .value(Text("Run", bundle: .module), \.run)
        let series: PlottableProjection<Model.Observation, String> = .value(seriesLabel, \.series)
        return LinePlot(lines, x: x, y: y, series: run)
            .foregroundStyle(by: series)
            .interpolationMethod(interpolation)
    }

    private func chart(_ visible: (lines: [Model.Observation], gaps: [Model.Gap], points: [Model.Observation])?) -> some View {
        let x: PlottableProjection<Model.Observation, Domain> = .value(positionLabel, \.position)
        let y: PlottableProjection<Model.Observation, Double> = .value(valueLabel, \.value)
        let series: PlottableProjection<Model.Observation, String> = .value(seriesLabel, \.series)
        let tooltipShape = RoundedRectangle(cornerRadius: theme.radii.control, style: .continuous)
        return Chart {
            if let baseline {
                let position = PlottableValue.value(valueLabel, baseline)
                (model.verticalDomain ? RuleMark(x: position) : RuleMark(y: position))
                    .foregroundStyle(theme.colors.secondary)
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
                    let bars = (model.verticalDomain ? BarPlot(model.observations, x: y, y: x) : BarPlot(model.observations, x: x, y: y)).foregroundStyle(by: series)
                    if stacked {
                        bars
                    } else {
                        bars.position(by: series, axis: model.verticalDomain ? .vertical : .horizontal)
                    }
                case .line(let interpolation, let area, _):
                    let runLabel = Text("Run", bundle: .module)
                    let run: PlottableProjection<Model.Observation, Int> = .value(runLabel, \.run)
                    let lines = visible?.lines ?? model.observations
                    if area {
                        AreaPlot(lines, x: x, y: y, series: run, stacking: .unstacked)
                            .foregroundStyle(by: series)
                            .interpolationMethod(interpolation ?? .linear)
                            .opacity(0.2)
                            .accessibilityHidden(true)
                    }
                    LinePlot(visible?.gaps ?? model.gaps, x: .value(positionLabel, \.position), y: .value(valueLabel, \.value), series: .value(runLabel, \.run))
                        .interpolationMethod(.linear)
                        .foregroundStyle(theme.colors.secondary)
                        .lineStyle(StrokeStyle(dash: [3, 3]))
                        .accessibilityHidden(true)
                    linePlot(lines, interpolation: interpolation ?? .linear)
                    PointPlot(visible?.points ?? model.points, x: x, y: y)
                        .foregroundStyle(by: series)
                        .accessibilityHidden(true)
            }
            if let inspected = inspectedPosition, let values = model.readings[inspected] {
                let position = PlottableValue.value(positionLabel, inspected)
                (model.verticalDomain ? RuleMark(y: position) : RuleMark(x: position))
                    .foregroundStyle(theme.colors.secondary)
                    .annotation(position: model.verticalDomain ? .trailing : .top, overflowResolution: .init(x: .fit(to: .chart), y: .fit(to: .chart))) {
                        VStack(alignment: .leading, spacing: theme.spacing.xs) {
                            inspectionHeading(inspected)
                                .fontWeight(.semibold)
                                .foregroundStyle(theme.colors.primary)
                            ForEach(values.enumerated(), id: \.offset) { _, observation in
                                inspectionReading(observation)
                                    .foregroundStyle(theme.colors.secondary)
                            }
                        }
                        .font(.caption)
                        .padding(theme.spacing.sm)
                        .surface(.panel, in: tooltipShape)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                    .accessibilityHidden(true)
            }
        }
    }

    // --- [PROJECTION]

    private func updatePlotFrames(_ frames: PlotFrames?, using proxy: ChartProxy) {
        let previousMinX = plotFrames.map { current in current.container.minX - current.plot.minX }
        plotFrames = frames
        guard let frames else {
            plotWidth = 0
            visiblePositions = nil
            return
        }
        plotWidth = model.scrollDomain == nil ? 0 : frames.container.width
        visiblePositions = visiblePositions(in: frames.container, plot: frames.plot, using: proxy)
        let currentMinX = frames.container.minX - frames.plot.minX
        if previousMinX != currentMinX, case .pointer = inspection {
            inspection = nil
        }
    }

    private func visiblePositions(in container: CGRect, plot: CGRect, using proxy: ChartProxy) -> Range<Int>? {
        guard visibleLength != nil, let positions = model.lineViewport?.positions, plot.width > container.width, container.width > 0,
            let first = positions.first, let last = positions.last,
            let leading = proxy.position(forX: first), let trailing = proxy.position(forX: last),
            leading.isFinite, trailing.isFinite, leading != trailing
        else { return nil }
        let direction: CGFloat = leading < trailing ? 1 : -1
        let start = direction * (container.minX - plot.minX)
        let end = direction * (container.maxX - plot.minX)
        guard start.isFinite, end.isFinite else { return nil }
        func coordinate(_ position: Domain) throws(ProjectionError) -> CGFloat {
            guard let x = proxy.position(forX: position), x.isFinite else { throw .unavailable }
            return x * direction
        }
        do {
            let lower = try positions.partitioningIndex { position in try coordinate(position) >= min(start, end) }
            let upper = try positions[lower...].partitioningIndex { position in try coordinate(position) > max(start, end) }
            return lower..<upper
        } catch {
            return nil
        }
    }

    private func visibleMarks(_ viewport: Model.LineViewport, positions: Range<Int>) -> (lines: [Model.Observation], gaps: [Model.Gap], points: [Model.Observation]) {
        viewport.series.reduce(into: (lines: [Model.Observation](), gaps: [Model.Gap](), points: [Model.Observation]())) { result, entry in
            let (indices, ascending) = entry
            let ranks = viewport.ranks[indices]
            let slice =
                ascending.map { isAscending in
                    let first = ranks.partitioningIndex { rank in isAscending ? rank >= positions.lowerBound : rank < positions.upperBound }
                    let last = ranks[first...].partitioningIndex { rank in isAscending ? rank >= positions.upperBound : rank < positions.lowerBound }
                    return model.observations[max(indices.lowerBound, first - 1)..<min(indices.upperBound, last + 1)]
                } ?? model.observations[indices]
            result.lines.append(contentsOf: slice)
            result.points.append(contentsOf: slice.lazy.filter { point in viewport.points.contains(point) })
            let sliceGaps: [Model.Gap] = zip(slice, slice.dropFirst()).lazy
                .filter { previous, next in previous.run != next.run }
                .flatMap { previous, next -> [Model.Gap] in
                    [(position: previous.position, value: previous.value, run: next.run), (position: next.position, value: next.value, run: next.run)]
                }
            result.gaps.append(contentsOf: sliceGaps)
        }
    }

    private func inspectionHeading(_ position: Domain) -> Text {
        let label =
            (position as? Date).map { date in Text(date, format: Date.FormatStyle(date: .abbreviated, time: .standard)) }
            ?? Text(verbatim: String(describing: position))
        return Text("\(positionLabel): \(label)", bundle: .module)
    }

    private func inspectionReading(_ observation: Model.Observation) -> Text {
        Text("\(Text(verbatim: observation.series)): \(Text(observation.value, format: .number))", bundle: .module)
    }

    private func nearestPosition(to coordinate: CGFloat, within viewport: ClosedRange<CGFloat>, using proxy: ChartProxy) -> Domain? {
        if !model.categories.isEmpty {
            let category = model.verticalDomain ? proxy.value(atY: coordinate, as: Domain.self) : proxy.value(atX: coordinate, as: Domain.self)
            guard let category, model.readings[category] != nil else { return nil }
            let center = model.verticalDomain ? proxy.position(forY: category) : proxy.position(forX: category)
            return center.map(viewport.contains) == true ? category : nil
        }
        let positions = model.readings.keys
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
        let forward = model.verticalDomain ? press.key == .downArrow : (press.key == .rightArrow) == (layoutDirection == .leftToRight)
        let keys = model.readings.keys
        guard !keys.isEmpty else { return .ignored }
        let index =
            switch press.key {
                case .home: keys.startIndex
                case .end: keys.endIndex - 1
                default:
                    inspectedPosition.flatMap(model.readings.index(forKey:)).map { index in
                        min(keys.endIndex - 1, max(keys.startIndex, index + (forward ? 1 : -1)))
                    } ?? (forward ? keys.startIndex : keys.endIndex - 1)
            }
        let position = keys[index]
        inspection = .keyboard(position)
        if let visibleLength, let start = visibleStart {
            let offset =
                if let leading = model.categories.firstIndex(of: start), let target = model.categories.firstIndex(of: position) {
                    Double(target - leading) + 0.5
                } else {
                    Model.distance(from: start, to: position)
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
                    model.verticalDomain
                    ? (container.minY - plot.minY)...(container.maxY - plot.minY)
                    : (container.minX - plot.minX)...(container.maxX - plot.minX)
                let coordinate = model.verticalDomain ? point.y - plot.minY : point.x - plot.minX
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
}
