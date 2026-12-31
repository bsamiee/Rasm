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

    public static let standard = Self()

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
        public var lowerLabel: LocalizedStringResource?
        public var upperLabel: LocalizedStringResource?
        public var weekdayEdge: HorizontalEdge = .leading

        public func hash(into hasher: inout Hasher) {
            hasher.combine(cellSize)
            hasher.combine(cellFillRatio)
            hasher.combine(legendSwatchScale)
            hasher.combine(legendSwatchCornerRatio)
            hasher.combine(intensityStops)
            hasher.combine(thresholds)
            hasher.combine(lowerLabel?.key)
            hasher.combine(upperLabel?.key)
            hasher.combine(weekdayEdge)
        }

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
        public var showsMenu: Bool = true

        var isRenderable: Bool {
            [width, height, scale].allSatisfy { $0.isFinite && $0 > 0 } && (width * scale).rounded(.up) * (height * scale).rounded(.up) < CGFloat(Int.max / MemoryLayout<SIMD4<Float>>.stride)
        }
    }

    public var xAxis: Visibility = .visible
    public var yAxis: Visibility = .visible
    public var legend: Visibility = .automatic
    public var legendEdge: Edge = .bottom
    public var legendAlignment: TextAlignment?
    public var ticks: Axis.Set = .horizontal
    public var grid: Axis.Set = [.horizontal, .vertical]
    public var tickColor: AdaptiveColor?
    public var gridColor: AdaptiveColor?
    public var background: AdaptiveColor?
    public var histogramColor: AdaptiveColor?
    public var emptyTitle: LocalizedStringResource?
    public var emptySymbol: String?
    public var showsHover: Bool = true
    public var pinsOnTap: Bool = true
    public var showsCallout: Bool = true
    public var inspectionSurface: SurfaceStyle.Tier = .panel
    public var inspectionColor: AdaptiveColor?
    public var ringColor: AdaptiveColor?
    public var handleColor: AdaptiveColor?
    public var handleCornerRadius: CGFloat?
    public var handlePadding: CGFloat?
    public var inspectionLineWidth: CGFloat?
    public var curveSegmentLength: Double = 2
    public var maximumCurveSegments: Int = 64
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
    public var barFillRatio: CGFloat = 0.8
    public var legendIndicatorSize: CGFloat?
    public var heatmap: Heatmap = Heatmap()
    public var export: Export? = Export()

    public func hash(into hasher: inout Hasher) {
        hasher.combine(xAxis)
        hasher.combine(yAxis)
        hasher.combine(legend)
        hasher.combine(legendEdge)
        hasher.combine(legendAlignment)
        hasher.combine(ticks.rawValue)
        hasher.combine(grid.rawValue)
        hasher.combine(tickColor)
        hasher.combine(gridColor)
        hasher.combine(background)
        hasher.combine(histogramColor)
        hasher.combine(emptyTitle?.key)
        hasher.combine(emptySymbol)
        hasher.combine(showsHover)
        hasher.combine(pinsOnTap)
        hasher.combine(showsCallout)
        hasher.combine(inspectionSurface)
        hasher.combine(inspectionColor)
        hasher.combine(ringColor)
        hasher.combine(handleColor)
        hasher.combine(handleCornerRadius)
        hasher.combine(handlePadding)
        hasher.combine(inspectionLineWidth)
        hasher.combine(curveSegmentLength)
        hasher.combine(maximumCurveSegments)
        hasher.combine(lineWidth)
        hasher.combine(seriesDashPatterns)
        hasher.combine(areaFillOpacity)
        hasher.combine(maximumVisibleMarks)
        hasher.combine(defaultMarkBudget)
        hasher.combine(maximumScrollWidth)
        hasher.combine(axisLineWidthMultiplier)
        hasher.combine(guideLineWidth)
        hasher.combine(guideDashPattern)
        hasher.combine(inspectionMarkSize)
        hasher.combine(inspectionRingWidth)
        hasher.combine(symbolSize)
        hasher.combine(barFillRatio)
        hasher.combine(legendIndicatorSize)
        hasher.combine(heatmap)
        hasher.combine(export)
    }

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

    @MainActor func empty(symbol: String) -> some View { ContentUnavailableView(emptyTitle ?? LocalizedStringResource("No Chart Data", bundle: .module), systemImage: emptySymbol ?? symbol) }

    func columns(for series: Int, across pixels: CGFloat?) -> Int {
        let drawn = pixels.flatMap { Int(exactly: $0.rounded(.up)) }.flatMap { $0 > 0 ? $0 : nil }
        return max(1, min((Int.max / 4) - 1, maximumVisibleMarks.map { $0 / max(1, series) / 4 } ?? drawn ?? defaultMarkBudget / 4))
    }
}

struct ChartAppearance<Series: Plottable & Hashable>: ViewModifier {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.resolvedPalette) private var palette
    @Environment(\.hairlineWidth) private var hairline

    let series: [Series]
    var overrides: [Series: Color] = [:]
    var labels: OrderedDictionary<Series, String>?
    var symbols: [Series: ChartSeriesStyle.Symbol] = [:]
    var xLabel: ((AxisValue) -> String?)?
    var yLabel: ((AxisValue) -> String?)?

    func body(content: Content) -> some View {
        let styles = palette.chartColors(for: series, overrides: overrides)
        return yAxis(xAxis(legend(colored(content, styles: styles), styles: styles))).background(chartStyle.background ?? theme.colors.canvas)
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
        case .automatic where xLabel == nil: content
        case .automatic, .visible: content.chartXAxis { axis(.horizontal, label: xLabel) }
        case .hidden: content.chartXAxis(.hidden)
        }
    }

    @ContentBuilder private func yAxis(_ content: some View) -> some View {
        switch chartStyle.yAxis {
        case .automatic where yLabel == nil: content
        case .automatic, .visible: content.chartYAxis { axis(.vertical, label: yLabel) }
        case .hidden: content.chartYAxis(.hidden)
        }
    }

    private func axis(_ direction: Axis.Set, label: ((AxisValue) -> String?)?) -> some AxisContent {
        let stroke = StrokeStyle(lineWidth: hairline * chartStyle.axisLineWidthMultiplier)
        return AxisMarks { tick in
            chartStyle.grid.contains(direction) ? AxisGridLine(stroke: stroke).foregroundStyle(chartStyle.gridColor ?? theme.colors.borderSubtle) : nil
            chartStyle.ticks.contains(direction) ? AxisTick(stroke: stroke).foregroundStyle(chartStyle.tickColor ?? theme.colors.border) : nil
            switch (label, label?(tick)) {
            case (_, let text?): AxisValueLabel { Text(verbatim: text).font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
            case (.some, nil): AxisMarkBuilder.buildBlock()
            case (nil, nil): AxisValueLabel().font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
            }
        }
    }

    // --- [LEGEND]

    @ContentBuilder private func legend(_ content: some View, styles: [AdaptiveColor]) -> some View {
        switch labels {
        case let labels? where !labels.isEmpty:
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
        return ForEach(zip(series, styles).filter { id, _ in labels[id] != nil }, id: \.0) { id, style in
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
    @Environment(\.displayedCalendar) private var calendar

    let data: ChartData<Position>
    let positions: ChartDimension<Position>?
    let values: ChartDimension<Double>?
    let positionAxis: Axis

    private var positionLabel: ((AxisValue) -> String?)? {
        let title = LocalizedStringResource("Value", bundle: .module)
        let text = SeriesText<Position>(positions: positions ?? .init(title), values: values ?? .init(title), domain: data.positions, locale: locale, calendar: calendar, supplied: data.supplied)
        let placed: (AxisValue) -> String? = { tick in tick.as(Double.self).flatMap { place in data.position(at: place).flatMap { key in data.offset(of: key) == place ? text.position(key) : nil } } }
        let keyed: (AxisValue) -> String? = { tick in tick.as(Position.PrimitivePlottable.self).map { key in text.position(key) } }
        return ChartData<Position>.isNumeric && positionAxis == .horizontal ? placed : positions?.text == nil ? nil : keyed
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
        return content.modifier(
            ChartAppearance(
                series: data.series.map(\.id), overrides: data.statedColors, labels: showsLegend ? names : [:], symbols: data.symbols(differentiatesWithoutColor: differentiatesWithoutColor),
                xLabel: positionAxis == .vertical ? valueLabel : positionLabel, yLabel: positionAxis == .vertical ? positionLabel : valueLabel))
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
        modifier(ChartAppearance(series: Array(series.uniqued()), overrides: colors))
    }

    public func chartAppearance<Position: Plottable & Sendable>(
        for data: ChartData<Position>, positions: ChartDimension<Position>? = nil, values: ChartDimension<Double>? = nil, style: SeriesPlotStyle = .line()
    ) -> some View where Position.PrimitivePlottable: Comparable & Hashable & Sendable {
        modifier(SeriesAppearance(data: data, positions: positions, values: values, positionAxis: style.positionAxis))
    }
}
