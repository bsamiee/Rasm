internal import Algorithms
public import Charts
public import Color
public import Foundation
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public enum SeriesPlotStyle: Sendable {
    public enum Points: Hashable, Sendable {
        case isolated
        case all
        case spaced(by: CGFloat = 7)
    }

    case bars(axis: Axis = .vertical, stacking: MarkStackingMethod? = nil)
    case line(interpolation: InterpolationMethod? = nil, area: Bool = false, minimumPointSpacing: CGFloat? = nil, points: Points = .isolated, showsExtrema: Bool = false)

    var isLine: Bool {
        switch self {
        case .bars: false
        case .line: true
        }
    }

    var isVertical: Bool {
        switch self {
        case .bars(let axis, _): axis == .horizontal
        case .line: false
        }
    }
}

@MemberwiseInit(.public) public struct ChartGuide<Position: Plottable & Sendable>: Sendable {
    public enum Anchor: Sendable {
        case at(Position)
        case after(Position)
        case value(Double)
    }

    @Init(label: "_") public let anchor: Anchor
    public var tone: SolvedColorScheme.Role = .secondary
    @Init(default: nil) public var label: LocalizedStringResource?
}

public struct SeriesMarks<Position: Plottable & Sendable>: ChartContent where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    private let data: ChartData<Position>
    private let style: SeriesPlotStyle
    private let guides: [ChartGuide<Position>]
    private let titles: (position: Text, value: Text, series: Text)
    private let visible: ClosedRange<Double>?
    private let columns: Int
    private let plotSize: CGSize
    private let differentiatesWithoutColor: Bool
    private let chartStyle: ChartStyle
    private let theme: Theme

    init(
        _ data: ChartData<Position>, titles: (position: Text, value: Text, series: Text), style: SeriesPlotStyle, guides: [ChartGuide<Position>], visible: ClosedRange<Double>?, columns: Int,
        plotSize: CGSize, differentiatesWithoutColor: Bool, chartStyle: ChartStyle, theme: Theme
    ) {
        self.data = data
        self.titles = titles
        self.style = style
        self.guides = guides
        self.visible = visible
        self.columns = columns
        self.plotSize = plotSize
        self.differentiatesWithoutColor = differentiatesWithoutColor
        self.chartStyle = chartStyle
        self.theme = theme
    }

    public init(
        _ data: ChartData<Position>, positions: LocalizedStringResource, values: LocalizedStringResource, series: LocalizedStringResource? = nil, style: SeriesPlotStyle = .line(),
        guides: [ChartGuide<Position>] = [], visible: ClosedRange<Position.PrimitivePlottable>? = nil, columns: Int? = nil, plotSize: CGSize = .zero, differentiatesWithoutColor: Bool = false,
        chartStyle: ChartStyle = ChartStyle(), theme: Theme = .default
    ) {
        let ends = visible.map { visible in [visible.lowerBound, visible.upperBound].compactMap(data.offset(of:)) }?.minAndMax()
        let series = series ?? LocalizedStringResource("Series", bundle: .module)
        self.init(
            data, titles: (Text(positions), Text(values), Text(series)), style: style, guides: guides, visible: ends.map { ends in ends.min...ends.max },
            columns: columns ?? chartStyle.columns(for: data.series.count, across: plotSize.width), plotSize: plotSize, differentiatesWithoutColor: differentiatesWithoutColor, chartStyle: chartStyle,
            theme: theme)
    }

    private var x: PlottableProjection<ChartData<Position>.Observation, Position.PrimitivePlottable> { .value(titles.position, \.position) }
    private var y: PlottableProjection<ChartData<Position>.Observation, Double> { .value(titles.value, \.value) }
    private var series: PlottableProjection<ChartData<Position>.Observation, Int> { .value(titles.series, \.series) }
    private var run: PlottableProjection<ChartData<Position>.Observation, Int> { .value(Text("Run", bundle: .module), \.run) }
    private var symbols: [Int: ChartSeriesStyle.Symbol] { data.symbols(differentiatesWithoutColor: differentiatesWithoutColor) }
    private var guideStroke: StrokeStyle { StrokeStyle(lineWidth: chartStyle.guideLineWidth, dash: chartStyle.guideDashPattern?.visible ?? [theme.spacing.xxs, theme.spacing.xxs]) }

    public var body: some ChartContent {
        switch style {
        case .bars(let axis, let stacking): bars(along: axis, stacking: stacking)
        case .line(let interpolation, let area, _, let points, let showsExtrema):
            let marks = data.lineMarks(in: visible, columns: columns, neighbors: interpolation == nil ? 1 : 2, marksExtremes: showsExtrema)
            lines(marks, interpolation: interpolation ?? .linear, area: area)
            dots(marksEverySample(points, in: marks) ? marks.lines + marks.points : marks.points)
        }
        ForEach(guides.enumerated(), id: \.offset) { _, guide in rule(for: guide) }
    }

    private func marksEverySample(_ points: SeriesPlotStyle.Points, in marks: ChartData<Position>.LineMarks) -> Bool {
        switch points {
        case .isolated: false
        case .all: true
        case .spaced(let minimum): marks.spacing(over: visible, across: plotSize.width).map { spacing in spacing >= minimum } ?? true
        }
    }

    // --- [MARKS]

    @ChartContentBuilder private func bars(along axis: Axis, stacking: MarkStackingMethod?) -> some ChartContent {
        let symbols = symbols
        switch (symbols.isEmpty, stacking) {
        case (true, nil): plot(along: axis, stacking: .unstacked).position(by: series, axis: axis == .horizontal ? .vertical : .horizontal)
        case (true, let stacking?): plot(along: axis, stacking: stacking)
        case (false, _):
            ForEach(data.observations.enumerated(), id: \.offset) { _, observation in
                let bar = bar(for: observation, along: axis, stacking: stacking).annotation(position: .overlay) { symbols[observation.series].map { symbol in cue(symbol) } }
                switch stacking {
                case nil: bar.position(by: .value(titles.series, observation.series), axis: axis == .horizontal ? .vertical : .horizontal)
                case .some: bar
                }
            }
        }
    }

    private func plot(along axis: Axis, stacking: MarkStackingMethod) -> some VectorizedChartContent<ChartData<Position>.Observation> {
        let observations = data.observations
        let plot = axis == .horizontal ? BarPlot(observations, x: y, y: x, stacking: stacking) : BarPlot(observations, x: x, y: y, stacking: stacking)
        return plot.foregroundStyle(by: series)
    }

    private func bar(for observation: ChartData<Position>.Observation, along axis: Axis, stacking: MarkStackingMethod?) -> some ChartContent {
        let position: PlottableValue<Position.PrimitivePlottable> = .value(titles.position, observation.position)
        let value: PlottableValue<Double> = .value(titles.value, observation.value)
        let mark = axis == .horizontal ? BarMark(x: value, y: position, stacking: stacking ?? .unstacked) : BarMark(x: position, y: value, stacking: stacking ?? .unstacked)
        return mark.foregroundStyle(by: .value(titles.series, observation.series))
    }

    private func cue(_ symbol: ChartSeriesStyle.Symbol) -> some View {
        symbol.shape.fill(theme.colors.canvas).frame(width: chartStyle.symbolSize, height: chartStyle.symbolSize).accessibilityHidden(true)
    }

    @ChartContentBuilder private func lines(_ marks: ChartData<Position>.LineMarks, interpolation: InterpolationMethod, area: Bool) -> some ChartContent {
        let samples = Dictionary(grouping: marks.lines, by: \.series)
        let cues = differentiatesWithoutColor && !chartStyle.seriesDashPatterns.isEmpty ? chartStyle.seriesDashPatterns : [[]]
        AreaPlot(area ? marks.lines : [], x: x, y: y, series: run, stacking: .unstacked).foregroundStyle(by: series).interpolationMethod(interpolation).opacity(chartStyle.areaFillOpacity)
            .accessibilityHidden(true)
        LinePlot(marks.bridges, x: x, y: y, series: run).interpolationMethod(.linear).foregroundStyle(theme.colors.secondary).lineStyle(guideStroke).accessibilityHidden(true)
        ForEach(Array(zip(data.series, cues.cycled())), id: \.0.id) { held, cue in
            let stroke = StrokeStyle(lineWidth: held.style.lineWidth ?? chartStyle.lineWidth, dash: (held.style.dash ?? cue).visible)
            LinePlot(samples[held.id] ?? [], x: x, y: y, series: run).foregroundStyle(by: series).lineStyle(stroke).interpolationMethod(interpolation)
        }
    }

    private func dots(_ points: [ChartData<Position>.Observation]) -> some ChartContent {
        let points = Dictionary(grouping: points, by: \.series)
        let symbols = symbols
        return ForEach(data.series, id: \.id) { held in PointPlot(points[held.id] ?? [], x: x, y: y).foregroundStyle(by: series).symbol(symbols[held.id]?.shape ?? .circle).accessibilityHidden(true) }
    }

    // --- [GUIDES]

    private var categoryLength: CGFloat {
        let scrolled: CGFloat? =
            switch style {
            case .bars: nil
            case .line(_, _, let spacing, _, _): spacing.flatMap { spacing in data.scrollWidth(spacing: spacing, limit: chartStyle.maximumScrollWidth) }
            }
        return (style.isVertical ? plotSize.height : max(plotSize.width, scrolled ?? 0)) / CGFloat(max(1, data.positions.count))
    }

    private func rule(for guide: ChartGuide<Position>) -> some ChartContent {
        let shift: CGFloat =
            switch (guide.anchor, ChartData<Position>.isCategorical) {
            case (.after, true): categoryLength / 2
            case (.after, false), (.at, _), (.value, _): 0
            }
        let mark: RuleMark? =
            switch guide.anchor {
            case .at(let position): rule(at: position.primitivePlottable)
            case .after(let position): data.boundary(after: position.primitivePlottable).map { position in rule(at: position) }
            case .value(let value): style.isVertical ? RuleMark(x: .value(titles.value, value)) : RuleMark(y: .value(titles.value, value))
            }
        return mark.map { mark in
            mark.foregroundStyle(theme.colors[guide.tone]).lineStyle(guideStroke).offset(x: style.isVertical ? 0 : shift, y: style.isVertical ? shift : 0).annotation(
                position: .top, alignment: .leading
            ) { guide.label.map { label in Text(label).font(theme.typography.caption2).foregroundStyle(theme.colors[guide.tone]) } }.accessibilityHidden(guide.label == nil)
        }
    }

    private func rule(at position: Position.PrimitivePlottable) -> RuleMark { style.isVertical ? RuleMark(y: .value(titles.position, position)) : RuleMark(x: .value(titles.position, position)) }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ChartStyle {
    func columns(for series: Int, across pixels: CGFloat?) -> Int {
        let drawn = pixels.flatMap { pixels in Int(exactly: pixels.rounded(.up)) }.flatMap { count in count > 0 ? count : nil }
        return max(1, maximumVisibleMarks.map { marks in marks / (4 * max(1, series)) } ?? drawn ?? defaultMarkBudget / 4)
    }
}

extension ChartData {
    func boundary(after position: Position.PrimitivePlottable) -> Position.PrimitivePlottable? {
        let next = positions.firstIndex(of: position).flatMap { index in positions[index...].dropFirst().first }
        let middle = next.flatMap(offset(of:)).flatMap { next in offset(of: position).flatMap { offset in self.position(at: (offset + next) / 2) } }
        return Self.isCategorical ? position : middle
    }
}
