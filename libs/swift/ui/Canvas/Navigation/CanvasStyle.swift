public import Color
public import CoreGraphics
public import Desktop
public import Effects
internal import MemberwiseInit
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CanvasStyle: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Image: Equatable, Sendable {
        public static let standard = Self()

        public var scaleRange: ClosedRange<CGFloat> = 0.5...5
        public var stepFactor: CGFloat = 1.25
        public var nearestSamplingMinimumZoom: CGFloat = 2
        public var pixelGrid: CanvasGridPolicy? = CanvasGridPolicy.pixelGrid
        public var maximumPreviewPixelDimension: Int = 2_560
        public var rubberBand: RubberBand? = .standard
        public var zoomTapCount: Int = 2
        public var zoomInputKinds: GestureInputKinds = [.pointer, .directTouch]
        public var showsZoomPointer: Bool = true
    }

    public static let standard = Self()
    public static let defaultSnappingViewportRadii: ClosedRange<CGFloat> = 8...12
    public static let defaultSnappingSwitchingDistance: CGFloat = 2
    public static let defaultAlignmentTolerance: CGFloat = 6
    public static let defaultAlignmentSearchMargin: CGFloat = 400

    public var grid: CanvasGridPolicy = CanvasGridPolicy.standard
    public var wheelPolicy: CanvasWheelPolicy = CanvasWheelPolicy.standard
    public var deceleration: DecelerationCurve = DecelerationCurve()
    public var coastStopThreshold: Double = 0.5
    public var touchReleaseWindow: Duration = VelocityEstimator.Method.window().span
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

@MemberwiseInit(.public) public struct CanvasGridPolicy: Equatable, Sendable {
    public static let standard = Self()
    public static let pixelGrid = Self(pattern: unsafe .init(.grid), width: 1, opacity: 0.315)

    public var pattern: Ornament.Pattern = unsafe .init(.dots)
    public var spacing: CGFloat = 24
    public var minimumSpacing: CGFloat = 12
    public var width: CGFloat = 2
    public var color: EffectColor = .theme(.border)
    public var opacity: CGFloat = 0.45
    public var maximumVisibleIntervals: Int = 512
    public var unitMinimumZoom: CGFloat = 8

    public func worldStep(in viewport: CanvasViewport) -> CGFloat {
        let pitch = spacing.isFinite && spacing > 0 ? spacing : Self.standard.spacing
        let smallest = minimumSpacing.isFinite && minimumSpacing > 0 ? minimumSpacing : Self.standard.minimumSpacing
        let doublings = max(0, ceil(log2(smallest) - log2(pitch * viewport.scale)))
        let step = pitch * exp2(doublings)
        return showsUnits(at: viewport.scale) ? 1 : step.isFinite ? step : pitch
    }

    func showsUnits(at scale: CGFloat) -> Bool { scale.isFinite && scale >= unitMinimumZoom }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var canvasStyle: CanvasStyle = .standard
    @Entry public var canvasNavigation: CanvasNavigation = .standard
}

extension View { public func canvasStyle(_ style: CanvasStyle) -> some View { environment(\.canvasStyle, style) } }

extension [CGFloat] { var visible: Self { filter { length in length.isFinite && length >= 0.1 } } }
