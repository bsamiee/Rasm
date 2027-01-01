public import Color
public import CoreGraphics
public import Desktop
public import Effects
public import Foundation
public import Imaging
public import Interface
internal import MemberwiseInit
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct CanvasStyle: Equatable, Sendable {
    @MemberwiseInit(.public) public struct Image: Equatable, Sendable {
        public static let standard = Self()

        public var scaleRange: ClosedRange<CGFloat> = 0.5...5
        public var nearestSamplingMinimumZoom: CGFloat = 2
        public var pixelGrid: CanvasGridPolicy? = CanvasGridPolicy.pixelGrid
        public var maximumPreviewPixelDimension: Int = 2_560
        public var previewQuality: CGFloat = 1
        public var tileDimension: Int = 2 * RasterSnapshot.tileDimension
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
    public var coastStopThreshold: Double = DecelerationCurve.defaultStopThreshold
    public var touchReleaseWindow: Duration = VelocityEstimator.Method.window().span
    public var overscan: CGFloat = 0.5
    public var panDrag: Drag.Configuration? = nil
    public var handleDrag: Drag.Configuration = .init(minimumDistance: 0)
    public var selectionInputKinds: GestureInputKinds = [.pointer, .directTouch]
    public var transformInputKinds: GestureInputKinds = .all
    public var minimumScaleDelta: CGFloat = MagnifyGesture().minimumScaleDelta
    public var minimumAngleDelta: Angle = RotateGesture().minimumAngleDelta
    public var keyboardNudgeStep: CGFloat = 1
    public var shiftNudgeMultiplier: CGFloat = 10
    public var shiftPanMultiplier: CGFloat = 5
    public var zoomPresets: [CGFloat] = [0.5, 1, 2]
    public var zoomFormat: FloatingPointFormatStyle<Double>.Percent = .percent.precision(.fractionLength(0...1))
    public var zoomStepFactor: CGFloat = 1.25
    public var smartZoomFactor: CGFloat = 2
    public var smartZoomTolerance: CGFloat = 1.05
    public var image: Image = Image.standard

    @MainActor var resolvedPanDrag: Drag.Configuration { panDrag ?? Drag.Configuration(minimumDistance: DragGesture().minimumDistance) }
}

@MemberwiseInit(.public) public struct CanvasGridPolicy: Equatable, Sendable {
    public static let standard = Self()
    public static let pixelGrid = Self(pattern: .grid, width: 1, opacity: 0.315)

    public var pattern: Ornament.Pattern = .dots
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
        let limit = CGFloat.greatestFiniteMagnitude
        switch min(smallest / viewport.scale, limit) {
        case _ where showsUnits(at: viewport.scale): return 1
        case let minimum where minimum > pitch:
            let exponent = minimum.exponent + (pitch.significand < minimum.significand ? 1 : 0)
            return CGFloat(sign: .plus, exponent: min(exponent, limit.exponent), significand: pitch.significand)
        default: return pitch
        }
    }

    func showsUnits(at scale: CGFloat) -> Bool { scale.isFinite && scale >= unitMinimumZoom }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues {
    @Entry public var canvasStyle: CanvasStyle = .standard
    @Entry public var canvasNavigation: CanvasNavigation = .standard
    @Entry public var canvasZoomShortcuts: CanvasZoomShortcuts = .init()
    @Entry public var canvasTitle: LocalizedStringResource = .init("Canvas", bundle: .module)
}

extension View { public func canvasStyle(_ style: CanvasStyle) -> some View { environment(\.canvasStyle, style) } }

extension [CGFloat] { var visible: Self { filter { $0.isFinite && $0 > 0 } } }
