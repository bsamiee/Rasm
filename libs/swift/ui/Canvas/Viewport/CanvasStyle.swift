public import CoreGraphics
public import Effects
internal import Foundation
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

public struct CanvasGridPolicy: Equatable, Sendable {
    public static let minimumAllowedSpacing: CGFloat = 4
    public static let defaultSpacing: CGFloat = 24
    public static let defaultMinimumSpacing: CGFloat = 12
    public static let defaultDiameter: CGFloat = 2
    public static let defaultStrokeWidth: CGFloat = 1
    public static let defaultOpacity: CGFloat = 0.45
    public static let defaultPixelGridOpacity: CGFloat = 0.315

    public static let standard = Self()
    public static let pixelGrid = Self(pattern: .grid, opacity: Self.defaultPixelGridOpacity)

    public let pattern: FieldEffect.GridPattern
    public let spacing: CGFloat
    public let minimumSpacing: CGFloat
    public let diameter: CGFloat
    public let strokeWidth: CGFloat
    public let maximumVisibleIntervals: Int
    public let color: Color?
    public let opacity: CGFloat

    public init(
        pattern: FieldEffect.GridPattern = .dots, spacing: CGFloat = Self.defaultSpacing, minimumSpacing: CGFloat = Self.defaultMinimumSpacing, diameter: CGFloat = Self.defaultDiameter,
        strokeWidth: CGFloat = Self.defaultStrokeWidth, color: Color? = nil, opacity: CGFloat = Self.defaultOpacity, maximumVisibleIntervals: Int = 512
    ) {
        self.pattern = pattern
        self.spacing = spacing.isFinite ? max(Self.minimumAllowedSpacing, spacing) : Self.defaultSpacing
        self.minimumSpacing = minimumSpacing.isFinite ? max(Self.minimumAllowedSpacing, minimumSpacing) : Self.defaultMinimumSpacing
        self.diameter = diameter.isFinite ? max(0, diameter) : Self.defaultDiameter
        self.strokeWidth = strokeWidth.isFinite ? max(0, strokeWidth) : Self.defaultStrokeWidth
        self.maximumVisibleIntervals = max(1, maximumVisibleIntervals)
        self.color = color
        self.opacity = opacity.isFinite ? min(max(0, opacity), 1) : Self.defaultOpacity
    }

    public func worldStep(in viewport: CanvasViewport) -> CGFloat {
        let step = spacing * exp2(max(0, ceil(log2(minimumSpacing) - log2(spacing * viewport.scale))))
        return viewport.showsPixelGrid ? 1 : step.isFinite ? step : spacing
    }
}

public enum CanvasSnapping: Equatable, Sendable {
    case free
    case grid
    case spacing(CGFloat)

    func worldStep(in viewport: CanvasViewport, grid: CanvasGridPolicy) -> CGFloat? {
        switch self {
        case .free: nil
        case .grid: grid.worldStep(in: viewport)
        case .spacing(let spacing): spacing.isFinite && spacing > 0 ? spacing : nil
        }
    }
}

public struct CanvasStyle: Equatable, Sendable {
    public struct Image: Equatable, Sendable {
        public static let standard = Self()

        public var scaleRange: ClosedRange<CGFloat>
        public var stepFactor: CGFloat
        public var doubleClickScale: CGFloat
        public var zoomedInTolerance: CGFloat
        public var pixelGrid: CanvasGridPolicy

        public init(scaleRange: ClosedRange<CGFloat> = 0.5...5, stepFactor: CGFloat = 1.25, doubleClickScale: CGFloat = 2, zoomedInTolerance: CGFloat = 1.05, pixelGrid: CanvasGridPolicy = .pixelGrid)
        {
            let validRange = scaleRange.lowerBound > 0 && (1 / scaleRange.lowerBound).isFinite && scaleRange.upperBound.isFinite
            self.scaleRange = validRange ? scaleRange : 0.5...5
            self.stepFactor = stepFactor.isFinite && stepFactor > 1 ? stepFactor : 1.25
            self.doubleClickScale = doubleClickScale.isFinite && doubleClickScale > 1 ? doubleClickScale : 2
            self.zoomedInTolerance = zoomedInTolerance.isFinite && zoomedInTolerance >= 1 ? zoomedInTolerance : 1.05
            self.pixelGrid = pixelGrid
        }
    }

    public static let standard = Self()
    public static let defaultSnappingViewportRadii: ClosedRange<CGFloat> = 8...12
    public static let defaultSnappingSwitchingDistance: CGFloat = 2

    public var grid: CanvasGridPolicy
    public var wheelPolicy: CanvasWheelPolicy
    public var panDragMinimumDistance: CGFloat
    public var handleDragMinimumDistance: CGFloat
    public var keyboardNudgeStep: CGFloat
    public var zoomPresets: [CGFloat]
    public var zoomStepFactor: CGFloat
    public var image: Image

    public init(
        grid: CanvasGridPolicy = .standard, wheelPolicy: CanvasWheelPolicy = .standard, panDragMinimumDistance: CGFloat = 10, handleDragMinimumDistance: CGFloat = 0, keyboardNudgeStep: CGFloat = 1,
        zoomPresets: [CGFloat] = [0.5, 1.0, 2.0], zoomStepFactor: CGFloat = 1.25, image: Image = .standard
    ) {
        self.grid = grid
        self.wheelPolicy = wheelPolicy
        self.panDragMinimumDistance = panDragMinimumDistance.isFinite && panDragMinimumDistance >= 0 ? panDragMinimumDistance : 10
        self.handleDragMinimumDistance = handleDragMinimumDistance.isFinite && handleDragMinimumDistance >= 0 ? handleDragMinimumDistance : 0
        self.keyboardNudgeStep = keyboardNudgeStep.isFinite && keyboardNudgeStep > 0 ? keyboardNudgeStep : 1
        let validPresets = zoomPresets.filter { preset in preset.isFinite && preset > 0 }
        self.zoomPresets = validPresets.isEmpty ? [0.5, 1.0, 2.0] : validPresets
        self.zoomStepFactor = zoomStepFactor.isFinite && zoomStepFactor > 1 ? zoomStepFactor : 1.25
        self.image = image
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var canvasStyle: CanvasStyle = .standard }

extension View { public func canvasStyle(_ style: CanvasStyle) -> some View { environment(\.canvasStyle, style) } }
