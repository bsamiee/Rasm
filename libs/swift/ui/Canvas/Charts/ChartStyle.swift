internal import Algorithms
public import Charts
internal import Interface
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

public struct ChartStyle: Equatable, Hashable, Sendable {
    public struct Heatmap: Equatable, Hashable, Sendable {
        public static let standard = Self()

        public var cellSize: CGFloat
        public var cellFillRatio: Double
        public var legendSwatchScale: CGFloat
        public var legendSwatchCornerRatio: CGFloat
        public var intensityStops: [Double] { didSet { intensityStops = Self.normalized(intensityStops) } }

        public init(cellSize: CGFloat = 13, cellFillRatio: Double = 0.84, legendSwatchScale: CGFloat = 0.78, legendSwatchCornerRatio: CGFloat = 0.25, intensityStops: [Double] = []) {
            self.cellSize = cellSize.isFinite && cellSize > 0 ? cellSize : 13
            self.cellFillRatio = cellFillRatio.isFinite && cellFillRatio > 0 ? min(cellFillRatio, 1) : 0.84
            self.legendSwatchScale = legendSwatchScale.isFinite && legendSwatchScale > 0 ? legendSwatchScale : 0.78
            self.legendSwatchCornerRatio = legendSwatchCornerRatio.isFinite && legendSwatchCornerRatio >= 0 ? min(legendSwatchCornerRatio, 0.5) : 0.25
            self.intensityStops = Self.normalized(intensityStops)
        }

        private static func normalized(_ stops: [Double]) -> [Double] {
            let valid = stops.filter(\.isFinite).map { min(max($0, 0), 1) }
            return valid.isEmpty ? [0, 0.25, 0.5, 0.75, 1] : valid
        }
    }

    public static let standard = Self()

    public var areaFillOpacity: Double
    public var defaultMarkBudget: Int
    public var lineWidth: CGFloat
    public var seriesDashPatterns: [[CGFloat]]
    public var maximumScrollWidth: CGFloat
    public var axisLineWidthMultiplier: CGFloat
    public var guideLineWidth: CGFloat
    public var guideDashPattern: [CGFloat]?
    public var legendIndicatorSize: CGFloat?
    public var heatmap: Heatmap

    public init(
        areaFillOpacity: Double = 0.2, defaultMarkBudget: Int = 256, lineWidth: CGFloat = 2, seriesDashPatterns: [[CGFloat]] = [[], [6, 4], [2, 3], [8, 3, 2, 3]],
        maximumScrollWidth: CGFloat = 100_000, axisLineWidthMultiplier: CGFloat = 1, guideLineWidth: CGFloat = 1, guideDashPattern: [CGFloat]? = nil, legendIndicatorSize: CGFloat? = nil,
        heatmap: Heatmap = .standard
    ) {
        self.areaFillOpacity = areaFillOpacity.isFinite ? min(max(areaFillOpacity, 0), 1) : 0.2
        self.defaultMarkBudget = max(1, defaultMarkBudget)
        self.lineWidth = lineWidth.isFinite && lineWidth > 0 ? lineWidth : 2
        self.seriesDashPatterns = seriesDashPatterns
        self.maximumScrollWidth = maximumScrollWidth.isFinite && maximumScrollWidth > 0 ? maximumScrollWidth : 100_000
        self.axisLineWidthMultiplier = axisLineWidthMultiplier.isFinite && axisLineWidthMultiplier > 0 ? axisLineWidthMultiplier : 1
        self.guideLineWidth = guideLineWidth.isFinite && guideLineWidth > 0 ? guideLineWidth : 1
        self.guideDashPattern = guideDashPattern.flatMap { pattern in
            let valid = pattern.filter { segment in segment.isFinite && segment > 0 }
            return valid.isEmpty ? nil : valid
        }
        self.legendIndicatorSize = legendIndicatorSize.flatMap { size in size.isFinite && size > 0 ? size : nil }
        self.heatmap = heatmap
    }
}

struct ChartAppearance<Series: Plottable & Hashable>: ViewModifier {
    @Environment(\.chartStyle) private var chartStyle
    @Environment(\.theme) private var theme
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.effectiveColorSchemeContrast) private var contrast
    @Environment(\.hairlineWidth) private var hairline

    let series: [Series]
    let overrides: [Series: Color]
    let showsAxes: Bool
    var labels: OrderedDictionary<Series, String>?
    var xLabel: (@MainActor (AxisValue) -> Text?)?
    var yLabel: (@MainActor (AxisValue) -> Text?)?

    private var colors: [Color] {
        let palette = theme.colors.chartSeries
        return (palette.isEmpty ? [theme.colors.accent] : palette).map { color in color.color(for: colorScheme, contrast: contrast).swiftUIColor }
    }

    func body(content: Content) -> some View {
        let palette = colors
        let axisStroke = showsAxes ? StrokeStyle(lineWidth: hairline * chartStyle.axisLineWidthMultiplier) : nil
        let range = zip(series, palette.cycled()).map { id, color in overrides[id] ?? color }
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

    @ContentBuilder private func chart(_ content: Content, palette: [Color], range: [Color]) -> some View {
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

    private func legend(_ labels: OrderedDictionary<Series, String>, colors: [Color]) -> some View {
        let indicatorSize = chartStyle.legendIndicatorSize ?? theme.spacing.xs
        return ForEach(Array(zip(series, colors)), id: \.0) { id, color in
            HStack(spacing: theme.spacing.xxs) {
                Circle().fill(color).frame(width: indicatorSize, height: indicatorSize).accessibilityHidden(true)
                labels[id].map { Text(verbatim: $0).font(theme.typography.caption) }
            }
        }
    }

    @ContentBuilder private func styled(_ content: Content, colors: [Color], range: [Color]) -> some View {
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
