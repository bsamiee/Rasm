internal import Color
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Sharpen: DrawnEffect {
    public var strength: Float = 0.5
    public var radius: EffectLength = .share(1.0 / 1080)
    public var contrast: ClosedRange<Float>? = 0.2...0.85

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = Adaptive_sharpen_parameters(
            light: .init(Gamut.sRGB.luminanceWeights), amount: min(max(strength, 0), 2), radius: Float(max(frame.points(radius), 0)),
            onset: max(0, contrast?.lowerBound ?? .greatestFiniteMagnitude), ceiling: max(0, contrast?.upperBound ?? .greatestFiniteMagnitude))
        return EffectDraw(FilterFunction.sharpen, record, reach: .square(record.radius), spread: .zero)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == Sharpen { public static var sharpen: Self { Self() } }
