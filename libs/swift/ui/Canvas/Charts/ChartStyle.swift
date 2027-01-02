internal import Algorithms
public import Charts
internal import Color
public import Foundation
public import Interface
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
    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct AxisLine: Hashable, Sendable {
        public var axes: Axis.Set
        public var color: AdaptiveColor?
        public var widthMultiplier: CGFloat = 1
        public var dash: [CGFloat] = []

        public func hash(into hasher: inout Hasher) {
            hasher.combine(axes.rawValue)
            hasher.combine(color)
            hasher.combine(widthMultiplier)
            hasher.combine(dash)
        }

        func stroke(on direction: Axis.Set, hairline: CGFloat) -> StrokeStyle? {
            axes.contains(direction) ? StrokeStyle(lineWidth: hairline * widthMultiplier, dash: dash.filter { $0.isFinite && $0 > 0 }) : nil
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Labels: Hashable, Sendable {
        public var emptyTitle: LocalizedStringResource?
        public var lowerIntensity: LocalizedStringResource?
        public var upperIntensity: LocalizedStringResource?

        public func hash(into hasher: inout Hasher) {
            hasher.combine(emptyTitle?.key)
            hasher.combine(lowerIntensity?.key)
            hasher.combine(upperIntensity?.key)
        }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Heatmap: Hashable, Sendable {
        public var cellSize: CGFloat = 13
        public var cellFillRatio: Double = 0.84
        public var legendSwatchScale: CGFloat = 0.78
        public var legendSwatchCornerRatio: CGFloat = 0.25
        public var intensityStops: [Double] = [0, 0.25, 0.5, 0.75, 1]
        public var thresholds: [Int]?
        public var weekdayEdge: HorizontalEdge = .leading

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
        public var dynamicRange: Image.DynamicRange? = .standard
        public var colorMode: ColorRenderingMode? = nil
        public var isOpaque: Bool = false
        public var maximumBitmapBytes: Int? = nil
        public var showsMenu: Bool = true

        var isRenderable: Bool { [width, height, scale].allSatisfy { $0.isFinite && $0 > 0 } && (width * scale).isFinite && (height * scale).isFinite }
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Inspection: Hashable, Sendable {
        public var showsHover: Bool = true
        public var pinsOnTap: Bool = true
        public var showsCallout: Bool = true
        public var calloutAnchor: UnitPoint?
        public var calloutInset: CGFloat?
        public var surface: SurfaceStyle.Tier = .panel
        public var color: AdaptiveColor?
        public var ringColor: AdaptiveColor?
        public var handleDrag: Drag.Configuration = Drag.Configuration()
        public var handleColor: AdaptiveColor?
        public var handleFill: AdaptiveColor?
        public var handleCornerRadius: CGFloat?
        public var handlePadding: CGFloat?
        public var lineWidth: CGFloat?
        public var markSize: CGFloat = 9
        public var labelInset: CGFloat = 18
        public var ringWidth: CGFloat = 2
    }

    @MemberwiseInit(.public, optionalsDefaultNil: true) public struct Marks: Hashable, Sendable {
        public var denseTickLimit: Int = 24
        public var curveSegmentLength: Double = 2
        public var maximumCurveSegments: Int = 64
        public var lineWidth: CGFloat = 2
        public var seriesDashPatterns: [[CGFloat]] = [[], [6, 4], [2, 3], [8, 3, 2, 3]]
        public var areaFillOpacity: Double = 0.2
        public var maximumVisibleMarks: Int?
        public var defaultMarkBudget: Int = 256
        public var guideLineWidth: CGFloat = 1
        public var guideDashPattern: [CGFloat]?
        public var symbolSize: CGFloat = 7
        public var barFillRatio: CGFloat = 0.8

        var margin: CGFloat { max(0, symbolSize, lineWidth) }

        func columns(for series: Int, across pixels: CGFloat?) -> Int {
            let drawn = pixels.flatMap { Int(exactly: $0.rounded(.up)) }.flatMap { $0 > 0 ? $0 : nil }
            return max(1, min((Int.max / 4) - 1, maximumVisibleMarks.map { $0 / max(1, series) / 4 } ?? drawn ?? defaultMarkBudget / 4))
        }
    }

    public var xAxis: Visibility = .visible
    public var yAxis: Visibility = .visible
    public var legend: Visibility = .automatic
    public var legendEdge: Edge = .bottom
    public var legendAlignment: TextAlignment?
    public var ticks: AxisLine = AxisLine(axes: .horizontal)
    public var grid: AxisLine = AxisLine(axes: [.horizontal, .vertical])
    public var background: AdaptiveColor?
    public var histogramColor: AdaptiveColor?
    public var labels: Labels = Labels()
    public var emptySymbol: String?
    public var inspection: Inspection = Inspection()
    public var marks: Marks = Marks()
    public var plotHeight: CGFloat = 180
    public var plotAspectRatio: CGFloat = 2
    public var compactPlotHeight: CGFloat = 100
    public var maximumScrollWidth: CGFloat = 100_000
    public var legendIndicatorSize: CGFloat?
    public var heatmap: Heatmap = Heatmap()
    public var export: Export? = Export()

    var legendPosition: AnnotationPosition {
        switch legendEdge {
        case .top: .top
        case .bottom: .bottom
        case .leading: .leading
        case .trailing: .trailing
        }
    }

    func alignment(default edge: TextAlignment) -> Alignment {
        switch legendAlignment ?? edge {
        case .leading: .leading
        case .center: .center
        case .trailing: .trailing
        }
    }

    @MainActor func empty(symbol: String) -> some View { ContentUnavailableView(labels.emptyTitle ?? LocalizedStringResource("No Chart Data", bundle: .module), systemImage: emptySymbol ?? symbol) }

}

struct ChartAppearance<Series: Hashable, Category: Plottable & Hashable>: ViewModifier {
    enum Ticks {
        case numbers([Double])
        case dates([Date])
        case categories([String])
        case bands([ChartBand])
    }

    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.hairlineWidth) private var hairline
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiates
    @Environment(\.locale) private var locale
    @Environment(\.displayedCalendar) private var calendar

    let series: [Series]
    let category: (Series) -> Category
    var overrides: [Series: Color] = [:]
    var labels: OrderedDictionary<Series, String>?
    var symbols: ((Bool) -> [Series: ChartSeriesStyle.Symbol])?
    var xLabel: ((AxisValue) -> String?)?
    var yLabel: ((AxisValue) -> String?)?
    var formats: ((Locale, Calendar) -> (((AxisValue) -> String?)?, ((AxisValue) -> String?)?))?
    var xTicks: Ticks?
    var yTicks: Ticks?

    func body(content: Content) -> some View {
        let styles = palette.chartColors(for: series, overrides: overrides)
        let chart = colored(content, styles: styles).foregroundStyle(styles[0])
        let (x, y) = formats?(locale, calendar) ?? (xLabel, yLabel)
        return yAxis(xAxis(legend(chart, styles: styles), label: x), label: y).background(chartStyle.background ?? theme.colors.canvas)
    }

    @ContentBuilder private func colored(_ content: Content, styles: [AdaptiveColor]) -> some View {
        switch series {
        case []: content.chartForegroundStyleScale(range: styles)
        case _ where Category.PrimitivePlottable.self == String.self: content.chartForegroundStyleScale(domain: series.map(category), range: styles)
        default:
            let colors = Dictionary(uniqueKeysWithValues: zip(series.lazy.map(category), styles))
            content.chartForegroundStyleScale(mapping: { (key: Category) in colors[key] ?? styles[0] })
        }
    }

    // --- [AXES]

    @ContentBuilder private func xAxis(_ content: some View, label: ((AxisValue) -> String?)?) -> some View {
        switch chartStyle.xAxis {
        case .automatic where label == nil && xTicks == nil: content
        case .automatic, .visible: content.chartXAxis { axis(.horizontal, values: xTicks, label: label) }
        case .hidden: content.chartXAxis(.hidden)
        }
    }

    @ContentBuilder private func yAxis(_ content: some View, label: ((AxisValue) -> String?)?) -> some View {
        switch chartStyle.yAxis {
        case .automatic where label == nil && yTicks == nil: content
        case .automatic, .visible: content.chartYAxis { axis(.vertical, values: yTicks, label: label) }
        case .hidden: content.chartYAxis(.hidden)
        }
    }

    private func axis(_ direction: Axis.Set, values: Ticks?, label: ((AxisValue) -> String?)?) -> some AxisContent {
        let grid = chartStyle.grid.stroke(on: direction, hairline: hairline)
        let ticks = chartStyle.ticks.stroke(on: direction, hairline: hairline)
        @AxisMarkBuilder func mark(_ tick: AxisValue) -> some AxisMark {
            grid.map { stroke in AxisGridLine(stroke: stroke).foregroundStyle(chartStyle.grid.color ?? theme.colors.borderSubtle) }
            ticks.map { stroke in AxisTick(stroke: stroke).foregroundStyle(chartStyle.ticks.color ?? theme.colors.border) }
            switch (label, label?(tick)) {
            case (_, let text?): AxisValueLabel { Text(verbatim: text).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
            case (.some, nil): AxisMarkBuilder.buildBlock()
            case (nil, nil): AxisValueLabel().font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            }
        }
        return switch values {
        case .numbers(let places): AxisMarks(values: places, content: mark)
        case .dates(let dates): AxisMarks(values: dates, content: mark)
        case .categories(let names): AxisMarks(values: names, content: mark)
        case .bands(let bands): AxisMarks(values: bands, content: mark)
        case nil: AxisMarks(content: mark)
        }
    }

    // --- [LEGEND]

    @ContentBuilder private func legend(_ content: some View, styles: [AdaptiveColor]) -> some View {
        switch labels {
        case let labels? where chartStyle.legend == .visible && !labels.isEmpty || chartStyle.legend == .automatic && labels.count > 1:
            content.chartLegend(position: chartStyle.legendPosition, alignment: chartStyle.alignment(default: .leading)) {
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
        let symbols = symbols?(differentiates) ?? [:]
        return ForEach(zip(series, styles).filter { id, _ in labels[id] != nil }, id: \.0) { id, style in
            HStack(spacing: theme.spacing.xxs) {
                (symbols[id]?.shape ?? .circle).fill(style).frame(width: size, height: size).accessibilityHidden(true)
                labels[id].map { label in Text(verbatim: label).font(theme.typography.caption) }
            }
        }
    }
}

extension ChartAppearance where Series == Int, Category == ChartBand {
    init<Position: Plottable & Sendable>(
        for data: ChartData<Position>, positions: ChartDimension<Position>?, values: ChartDimension<Double>?, positionAxis: Axis, positionTicks: [Double]? = nil, valueTicks: [Double]? = nil
    ) where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
        let vertical = positionAxis == .vertical
        let places = positionTicks.map { places -> Ticks in
            switch positionAxis {
            case _ where ChartData<Position>.isCategorical: .categories(places.compactMap { data.position(at: $0) as? String })
            case .vertical: .bands(places.compactMap { Int(exactly: $0).map(ChartBand.init) })
            case .horizontal where ChartData<Position>.isDated: .dates(places.map(Date.init(timeIntervalSinceReferenceDate:)))
            case .horizontal: .numbers(places)
            }
        }
        let levels = valueTicks.map(Ticks.numbers)
        self.init(
            series: data.series.map(\.id), category: ChartBand.init, overrides: data.statedColors, labels: data.names, symbols: data.symbols(differentiatesWithoutColor:),
            formats: { locale, calendar in
                let title = LocalizedStringResource("Value", bundle: .module)
                let text = SeriesText<Position>(
                    positions: positions ?? .init(title), values: values ?? .init(title), domain: data.positions, locale: locale, calendar: calendar, supplied: data.supplied)
                func placed(_ place: Double) -> String? { data.position(at: place).flatMap { key in key is any BinaryInteger && place != place.rounded() ? nil : text.position(key) } }
                let label: ((AxisValue) -> String?)? =
                    switch positionAxis {
                    case .vertical where !ChartData<Position>.isCategorical: { tick in tick.as(ChartBand.self).flatMap(data.position(in:)).map(text.position) }
                    case .horizontal where ChartData<Position>.isNumeric: { tick in tick.as(Double.self).flatMap(placed) }
                    default: positions?.text == nil ? nil : { tick in tick.as(Position.PrimitivePlottable.self).map(text.position) }
                    }
                let value = values?.axisLabel(in: locale)
                return vertical ? (value, label) : (label, value)
            }, xTicks: vertical ? levels : places, yTicks: vertical ? places : levels)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ResolvedPalette {
    func chartColors<Series: Hashable>(for series: [Series], overrides: [Series: Color]) -> [AdaptiveColor] {
        let palette = chartSeries.isEmpty ? [self[.accent]] : chartSeries
        return series.isEmpty ? palette.map(AdaptiveColor.init(uniform:)) : zip(series, palette.cycled()).map { id, color in overrides[id].map(AdaptiveColor.init) ?? AdaptiveColor(uniform: color) }
    }
}

extension EnvironmentValues { @Entry public var chartStyle: ChartStyle = ChartStyle() }

extension View {
    public func chartStyle(_ change: @escaping (inout ChartStyle) -> Void) -> some View { transformEnvironment(\.chartStyle, transform: change) }

    public func chartAppearance<Series: Plottable & Hashable>(series: [Series], colors: [Series: Color] = [:]) -> some View {
        modifier(ChartAppearance(series: Array(series.uniqued()), category: { $0 }, overrides: colors))
    }

    public func chartAppearance<Position: Plottable & Sendable>(
        for data: ChartData<Position>, positions: ChartDimension<Position>? = nil, values: ChartDimension<Double>? = nil, style: SeriesPlotStyle = .line()
    ) -> some View where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
        modifier(ChartAppearance(for: data, positions: positions, values: values, positionAxis: style.layout.position))
    }
}
