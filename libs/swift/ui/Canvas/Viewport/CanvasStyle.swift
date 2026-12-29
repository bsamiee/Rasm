public import CoreGraphics
public import Effects
public import Interface
internal import MemberwiseInit
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CanvasGridPolicy: Equatable, Sendable {
    public static let standard = Self()
    public static let pixelGrid = Self(pattern: unsafe .init(.grid), width: 1, opacity: 0.315)

    public var pattern: Ornament.Pattern = unsafe .init(.dots)
    public var spacing: CGFloat = 24
    public var minimumSpacing: CGFloat = 12
    public var width: CGFloat = 2
    public var color: EffectColor = .theme(\.border)
    public var opacity: CGFloat = 0.45
    public var maximumVisibleIntervals: Int = 512

    public func worldStep(in viewport: CanvasViewport) -> CGFloat {
        let pitch = spacing.isFinite && spacing > 0 ? spacing : Self.standard.spacing
        let smallest = minimumSpacing.isFinite && minimumSpacing > 0 ? minimumSpacing : Self.standard.minimumSpacing
        let doublings = max(0, ceil(log2(smallest) - log2(pitch * viewport.scale)))
        let step = pitch * exp2(doublings)
        return viewport.showsPixelGrid ? 1 : step.isFinite ? step : pitch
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

@MemberwiseInit(.public) public struct CanvasStyle: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Image: Equatable, Sendable {
        public static let standard = Self()

        public var scaleRange: ClosedRange<CGFloat> = 0.5...5
        public var stepFactor: CGFloat = 1.25
        public var nearestSamplingMinimumZoom: CGFloat = CanvasViewport.defaultNearestSamplingMinimumZoom
        public var pixelGridMinimumZoom: CGFloat = CanvasViewport.defaultPixelGridMinimumZoom
        public var pixelGrid: CanvasGridPolicy? = CanvasGridPolicy.pixelGrid
        public var maximumPreviewPixelDimension: Int = 2_560
    }

    public static let standard = Self()
    public static let defaultSnappingViewportRadii: ClosedRange<CGFloat> = 8...12
    public static let defaultSnappingSwitchingDistance: CGFloat = 2

    public var grid: CanvasGridPolicy = CanvasGridPolicy.standard
    public var wheelPolicy: CanvasWheelPolicy = CanvasWheelPolicy.standard
    public var panDragMinimumDistance: CGFloat = 10
    public var handleDragMinimumDistance: CGFloat = 0
    public var keyboardNudgeStep: CGFloat = 1
    public var shiftNudgeMultiplier: CGFloat = 10
    public var shiftPanMultiplier: CGFloat = 5
    public var zoomPresets: [CGFloat] = [0.5, 1, 2]
    public var zoomStepFactor: CGFloat = Image.standard.stepFactor
    public var smartZoomFactor: CGFloat = 2
    public var smartZoomTolerance: CGFloat = 1.05
    public var image: Image = Image.standard
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var canvasStyle: CanvasStyle = .standard }

extension View { public func canvasStyle(_ style: CanvasStyle) -> some View { environment(\.canvasStyle, style) } }
