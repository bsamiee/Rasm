internal import Color
internal import Encoding
internal import Imaging
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Sharpen: DrawnEffect {
    public var strength: Float = 0.5
    public var radius: EffectLength = .share(1.0 / 1080)
    public var contrast: ClosedRange<Float>? = 0.2...0.85

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = Adaptive_sharpen_parameters(
            light: .init(Gamut.sRGB.luminanceWeights), amount: strength, radius: Float(frame.points(radius)), onset: contrast?.lowerBound ?? .greatestFiniteMagnitude,
            ceiling: contrast?.upperBound ?? .greatestFiniteMagnitude)
        return EffectDraw(record, reach: .square(record.held.radius), spread: .zero, dithers: true)
    }
}
