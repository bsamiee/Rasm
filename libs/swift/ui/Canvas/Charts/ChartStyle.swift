internal import Algorithms
public import Charts
internal import Foundation
internal import Interface
internal import MemberwiseInit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct ChartSeriesStyle: Hashable, Sendable {
    public enum Symbol: Hashable, CaseIterable, Sendable {
        case circle, square, diamond, triangle, pentagon, plus, cross, asterisk

        var shape: BasicChartSymbolShape {
            switch self {
            case .circle: .circle
            case .square: .square
            case .diamond: .diamond
            case .triangle: .triangle
            case .pentagon: .pentagon
            case .plus: .plus
            case .cross: .cross
            case .asterisk: .asterisk
            }
        }
    }

    public var color: Color?
    public var lineWidth: CGFloat?
    public var dash: [CGFloat]?
    public var symbol: Symbol?
}

@MemberwiseInit(.public, optionalsDefaultNil: true) public struct ChartStyle: Hashable, Sendable {
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Heatmap: Hashable, Sendable {
        public var cellSize: CGFloat = 13
        public var cellFillRatio: Double = 0.84
        public var legendSwatchScale: CGFloat = 0.78
        public var legendSwatchCornerRatio: CGFloat = 0.25
        public var intensityStops: [Double] = [0, 0.25, 0.5, 0.75, 1]
        public var thresholds: [Int]?

        var fillRatio: Double { min(max(0, cellFillRatio), 1) }

        var usableStops: [Double] {
            let stops = intensityStops.filter(\.isFinite).map { stop in min(max(stop, 0), 1) }
            return stops.isEmpty ? Self().intensityStops : stops
        }
    }

    @MemberwiseInit(.public) public struct Export: Hashable, Sendable {
        public var width: CGFloat = 960
        public var height: CGFloat = 540
        public var scale: CGFloat = 2
    }

    public var xAxis: Visibility = .visible
    public var yAxis: Visibility = .visible
    public var legend: Visibility = .automatic
    public var showsHover: Bool = true
    public var lineWidth: CGFloat = 2
    public var seriesDashPatterns: [[CGFloat]] = [[], [6, 4], [2, 3], [8, 3, 2, 3]]
    public var areaFillOpacity: Double = 0.2
    public var maximumVisibleMarks: Int?
    public var defaultMarkBudget: Int = 256
    public var maximumScrollWidth: CGFloat = 100_000
    public var axisLineWidthMultiplier: CGFloat = 1
    public var guideLineWidth: CGFloat = 1
    public var guideDashPattern: [CGFloat]?
    public var inspectionMarkSize: CGFloat = 9
    public var inspectionRingWidth: CGFloat = 2
    public var symbolSize: CGFloat = 7
    public var legendIndicatorSize: CGFloat?
    public var heatmap: Heatmap = Heatmap()
    @Init(default: Export()) public var export: Export?
}

struct ChartAppearance<Series: Plottable & Hashable>: ViewModifier {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline

    let series: [Series]
    var overrides: [Series: Color] = [:]
    var labels: OrderedDictionary<Series, String>?
    var symbols: [Series: ChartSeriesStyle.Symbol] = [:]
    var xLabel: ((AxisValue) -> String?)?
    var yLabel: ((AxisValue) -> String?)?

    func body(content: Content) -> some View {
        let styles = theme.chartColors(for: series, overrides: overrides)
        return yAxis(xAxis(legend(colored(content, styles: styles), styles: styles))).background(theme.colors.canvas)
    }

    @ContentBuilder private func colored(_ content: Content, styles: [AdaptiveColor]) -> some View {
        switch series {
        case []: content.chartForegroundStyleScale(range: styles).foregroundStyle(styles[0])
        default: content.chartForegroundStyleScale(domain: series, range: styles, type: .category).foregroundStyle(styles[0])
        }
    }

    // --- [AXES]

    @ContentBuilder private func xAxis(_ content: some View) -> some View {
        switch chartStyle.xAxis {
        case .automatic: content
        case .visible: content.chartXAxis { axis(showsTicks: true, label: xLabel) }
        case .hidden: content.chartXAxis(.hidden)
        }
    }

    @ContentBuilder private func yAxis(_ content: some View) -> some View {
        switch chartStyle.yAxis {
        case .automatic: content
        case .visible: content.chartYAxis { axis(showsTicks: false, label: yLabel) }
        case .hidden: content.chartYAxis(.hidden)
        }
    }

    private func axis(showsTicks: Bool, label: ((AxisValue) -> String?)?) -> some AxisContent {
        let stroke = StrokeStyle(lineWidth: hairline * chartStyle.axisLineWidthMultiplier)
        return AxisMarks { tick in
            AxisGridLine(stroke: stroke).foregroundStyle(theme.colors.borderSubtle)
            switch showsTicks {
            case true: AxisTick(stroke: stroke).foregroundStyle(theme.colors.border)
            case false: AxisMarkBuilder.buildBlock()
            }
            switch label?(tick) {
            case let text?: AxisValueLabel { Text(verbatim: text).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
            case nil: AxisValueLabel().font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            }
        }
    }

    // --- [LEGEND]

    @ContentBuilder private func legend(_ content: some View, styles: [AdaptiveColor]) -> some View {
        switch labels {
        case let labels? where !labels.isEmpty:
            content.chartLegend(position: .bottom, alignment: .leading) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.spacing.sm) { entries(labels, styles: styles) }
                    VStack(alignment: .leading, spacing: theme.spacing.xxs) { entries(labels, styles: styles) }
                }
            }
        case .some: content.chartLegend(.hidden)
        case nil: content
        }
    }

    private func entries(_ labels: OrderedDictionary<Series, String>, styles: [AdaptiveColor]) -> some View {
        let size = chartStyle.legendIndicatorSize ?? theme.spacing.xs
        return ForEach(Array(zip(series, styles)), id: \.0) { id, style in
            HStack(spacing: theme.spacing.xxs) {
                (symbols[id]?.shape ?? .circle).fill(style).frame(width: size, height: size).accessibilityHidden(true)
                labels[id].map { label in Text(verbatim: label).font(theme.typography.caption) }
            }
        }
    }
}

private struct SeriesAppearance<Position: Plottable & Sendable>: ViewModifier where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiatesWithoutColor
    @Environment(\.chartStyle.legend) private var legend
    @Environment(\.locale) private var locale
    @Environment(\.zonedCalendar) private var calendar

    let data: ChartData<Position>
    let positions: ChartDimension<Position>?
    let values: ChartDimension<Double>?
    let isVertical: Bool

    private var positionLabel: ((AxisValue) -> String?)? {
        positions?.text.map { text in { tick in tick.as(Position.PrimitivePlottable.self).flatMap(Position.init(primitivePlottable:)).map { position in text(position, locale) } } }
    }

    private var valueLabel: ((AxisValue) -> String?)? { values?.text.map { text in { tick in tick.as(Double.self).map { value in text(value, locale) } } } }

    func body(content: Content) -> some View {
        let names = data.names
        let showsLegend =
            switch legend {
            case .automatic: names.count > 1
            case .visible: true
            case .hidden: false
            }
        let colors = Dictionary(uniqueKeysWithValues: data.series.compactMap { series in series.style.color.map { color in (series.id, color) } })
        return content.modifier(
            ChartAppearance(
                series: names.keys.elements, overrides: colors, labels: showsLegend ? names : [:], symbols: data.symbols(differentiatesWithoutColor: differentiatesWithoutColor),
                xLabel: isVertical ? valueLabel : positionLabel, yLabel: isVertical ? positionLabel : valueLabel))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Theme {
    fileprivate func chartColors<Series: Hashable>(for series: [Series], overrides: [Series: Color]) -> [AdaptiveColor] {
        let palette = colors.chartSeries.isEmpty ? [colors.accent] : colors.chartSeries
        return series.isEmpty ? palette : zip(series, palette.cycled()).map { id, color in overrides[id].map(AdaptiveColor.init) ?? color }
    }
}

extension EnvironmentValues {
    @Entry public var chartStyle: ChartStyle = ChartStyle()

    var zonedCalendar: Calendar {
        var zoned = calendar
        (zoned.locale, zoned.timeZone) = (locale, timeZone)
        return zoned
    }
}

extension View {
    public func chartStyle(_ change: @escaping (inout ChartStyle) -> Void) -> some View { transformEnvironment(\.chartStyle, transform: change) }

    public func chartAppearance<Series: Plottable & Hashable>(series: [Series], colors: [Series: Color] = [:]) -> some View {
        modifier(ChartAppearance(series: Array(series.uniqued()), overrides: colors))
    }

    public func chartAppearance<Position: Plottable & Sendable>(
        for data: ChartData<Position>, positions: ChartDimension<Position>? = nil, values: ChartDimension<Double>? = nil, style: SeriesPlotStyle = .line()
    ) -> some View where Position.PrimitivePlottable: Comparable & Hashable & Sendable { modifier(SeriesAppearance(data: data, positions: positions, values: values, isVertical: style.isVertical)) }
}
