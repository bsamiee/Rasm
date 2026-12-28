internal import CoreGraphics
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct Debanding: DrawnEffect {
    public var radius: EffectLength = .share(16 / 1080)
    public var threshold: Float = 2 / 255
    public var dither: Float = 1
    public var step: Float = 1 / 255

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let reach = min(max(0, frame.points(radius)), max(frame.bounds.width, frame.bounds.height))
        return EffectDraw(Deband(radius: Float(reach), threshold: threshold.held(), dither: dither.held(), step: step.held()), reach: .square(Float(reach)))
    }
}

@MemberwiseInit(.public) public struct EdgeAntialias: DrawnEffect {
    public var threshold: Float = 0.06
    public var searchLength: UInt8 = 12
    public var protection: Image? = nil

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let search = UInt32(max(1, Double(searchLength) * frame.budget.sampleScale))
        let record = Antialias(light: .init(), threshold: min(threshold.held(), 1), search: search, encoded: 0)
        return EffectDraw(record, picture: protection.map(FieldPicture.image), reach: .square(Float(search) * Float(frame.context.pixelLength)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Float { fileprivate func held() -> Float { isFinite ? max(0, self) : 0 } }

extension SurfaceEffect where Self == Debanding { public static var deband: Self { Self() } }
extension SurfaceEffect where Self == EdgeAntialias { public static var edgeAntialias: Self { Self() } }
