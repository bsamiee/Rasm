public import CoreGraphics
public import SwiftUI

// --- [MODELS] --------------------------------------------------------------------------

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
    public var axisLineWidthMultiplier: CGFloat
    public var guideLineWidth: CGFloat
    public var guideDashPattern: [CGFloat]?
    public var legendIndicatorSize: CGFloat?
    public var heatmap: Heatmap

    public init(
        areaFillOpacity: Double = 0.2, defaultMarkBudget: Int = 256, axisLineWidthMultiplier: CGFloat = 1, guideLineWidth: CGFloat = 1, guideDashPattern: [CGFloat]? = nil,
        legendIndicatorSize: CGFloat? = nil, heatmap: Heatmap = .standard
    ) {
        self.areaFillOpacity = areaFillOpacity.isFinite ? min(max(areaFillOpacity, 0), 1) : 0.2
        self.defaultMarkBudget = max(1, defaultMarkBudget)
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var chartStyle: ChartStyle = .standard }

extension View { public func chartStyle(_ style: ChartStyle) -> some View { environment(\.chartStyle, style) } }
