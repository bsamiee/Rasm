internal import Algorithms
public import Charts
internal import Interface
internal import MemberwiseInit
internal import OrderedCollections
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct ChartSeriesStyle: Equatable, Hashable, Sendable {
    public enum Symbol: Equatable, Hashable, CaseIterable, Sendable {
        case circle
        case square
        case diamond
        case triangle
        case cross
        case plus
    }

    public var color: Color?
    public var lineWidth: CGFloat?
    public var dash: [CGFloat]?
    public var symbol: Symbol?

    public init(color: Color? = nil, lineWidth: CGFloat? = nil, dash: [CGFloat]? = nil, symbol: Symbol? = nil) {
        self.color = color
        self.lineWidth = lineWidth.flatMap { width in width.isFinite && width > 0 ? width : nil }
        self.dash = dash.flatMap { pattern in
            let valid = pattern.filter { segment in segment.isFinite && segment > 0 }
            return valid.isEmpty ? nil : valid
        }
        self.symbol = symbol
    }
}

extension ChartSeriesStyle.Symbol {
    internal var shape: BasicChartSymbolShape {
        switch self {
        case .circle: .circle
        case .square: .square
        case .diamond: .diamond
        case .triangle: .triangle
        case .cross: .cross
        case .plus: .plus
        }
    }
}

@MemberwiseInit(.public) public struct ChartStyle: Equatable, Hashable, Sendable {
    @MemberwiseInit(.public) public struct Heatmap: Equatable, Hashable, Sendable {
        public static let standard = Self()

        public var cellSize: CGFloat = 13
        public var cellFillRatio: Double = 0.84
        public var legendSwatchScale: CGFloat = 0.78
        public var legendSwatchCornerRatio: CGFloat = 0.25
        public var intensityStops: [Double] = [0, 0.25, 0.5, 0.75, 1]

        var fillRatio: Double { min(max(0, cellFillRatio), 1) }

        var usableStops: [Double] {
            let stops = intensityStops.filter(\.isFinite).map { min(max($0, 0), 1) }
            return stops.isEmpty ? Self.standard.intensityStops : stops
        }
    }

    public static let standard = Self()

    public var areaFillOpacity: Double = 0.2
    public var defaultMarkBudget: Int = 256
    public var lineWidth: CGFloat = 2
    public var seriesDashPatterns: [[CGFloat]] = [[], [6, 4], [2, 3], [8, 3, 2, 3]]
    public var maximumScrollWidth: CGFloat = 100_000
    public var axisLineWidthMultiplier: CGFloat = 1
    public var guideLineWidth: CGFloat = 1
    public var guideDashPattern: [CGFloat]? = nil
    public var legendIndicatorSize: CGFloat? = nil
    public var heatmap: Heatmap = .standard
}

struct ChartAppearance<Series: Plottable & Hashable>: ViewModifier {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.hairlineWidth) private var hairline

    let series: [Series]
    let overrides: [Series: Color]
    let showsAxes: Bool
    var labels: OrderedDictionary<Series, String>?
    var xLabel: (@MainActor (AxisValue) -> Text?)?
    var yLabel: (@MainActor (AxisValue) -> Text?)?

    func body(content: Content) -> some View {
        let palette = theme.colors.chartSeries.isEmpty ? [theme.colors.accent] : theme.colors.chartSeries
        let axisStroke = showsAxes ? StrokeStyle(lineWidth: hairline * chartStyle.axisLineWidthMultiplier) : nil
        let range = zip(series, palette.cycled()).map { id, color in overrides[id].map(AdaptiveColor.init) ?? color }
        return chart(content, palette: palette, range: range).chartXAxis {
            axisStroke.map { stroke in
                AxisMarks { tick in
                    AxisGridLine(stroke: stroke).foregroundStyle(theme.colors.borderSubtle)
                    AxisTick(stroke: stroke).foregroundStyle(theme.colors.border)
                    switch xLabel?(tick) {
                    case let text?: AxisValueLabel { text.font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                    case nil: AxisValueLabel().font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                    }
                }
            }
        }.chartYAxis {
            axisStroke.map { stroke in
                AxisMarks { tick in
                    AxisGridLine(stroke: stroke).foregroundStyle(theme.colors.borderSubtle)
                    switch yLabel?(tick) {
                    case let text?: AxisValueLabel { text.font(theme.typography.caption) }.foregroundStyle(theme.colors.secondary)
                    case nil: AxisValueLabel().font(theme.typography.caption).foregroundStyle(theme.colors.secondary)
                    }
                }
            }
        }.background(theme.colors.canvas)
    }

    @ContentBuilder private func chart(_ content: Content, palette: [AdaptiveColor], range: [AdaptiveColor]) -> some View {
        let styled = styled(content, colors: palette, range: range)
        switch labels {
        case let labels? where !labels.isEmpty:
            styled.chartLegend(position: .bottom, alignment: .leading) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: theme.spacing.sm) { legend(labels, colors: range) }
                    VStack(alignment: .leading, spacing: theme.spacing.xxs) { legend(labels, colors: range) }
                }
            }
        case .some: styled.chartLegend(.hidden)
        case nil: styled
        }
    }

    private func legend(_ labels: OrderedDictionary<Series, String>, colors: [AdaptiveColor]) -> some View {
        let indicatorSize = chartStyle.legendIndicatorSize ?? theme.spacing.xs
        return ForEach(Array(zip(series, colors)), id: \.0) { id, color in
            HStack(spacing: theme.spacing.xxs) {
                Circle().fill(color).frame(width: indicatorSize, height: indicatorSize).accessibilityHidden(true)
                labels[id].map { Text(verbatim: $0).font(theme.typography.caption) }
            }
        }
    }

    @ContentBuilder private func styled(_ content: Content, colors: [AdaptiveColor], range: [AdaptiveColor]) -> some View {
        switch series {
        case []: content.chartForegroundStyleScale(range: colors).foregroundStyle(colors[0])
        default: content.chartForegroundStyleScale(domain: series, range: range, type: .category).foregroundStyle(colors[0])
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var chartStyle: ChartStyle = .standard }

extension View { public func chartStyle(_ style: ChartStyle) -> some View { environment(\.chartStyle, style) } }

extension View {
    public func chartAppearance<Series: Plottable & Hashable>(series: [Series], colors: [Series: Color] = [:], showsAxes: Bool = true) -> some View {
        modifier(ChartAppearance(series: Array(series.uniqued()), overrides: colors, showsAxes: showsAxes))
    }
}
