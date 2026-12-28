internal import CoreGraphics
internal import Encoding
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Debanding: DrawnEffect {
    public var radius: EffectLength = .share(16 / 1080)
    public var threshold: Float = 2 / 255
    public var dither: Float = 1
    public var step: Float = 1 / 255

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = Deband(radius: Float(min(frame.points(radius), max(frame.bounds.width, frame.bounds.height))), threshold: threshold, dither: dither, step: step)
        return EffectDraw(record, reach: .square(record.held.radius))
    }
}

@MemberwiseInit(.public) public struct EdgeAntialias: DrawnEffect {
    public var threshold: Float = 0.06
    public var searchLength: UInt8 = 12
    public var protection: Image? = nil

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = Antialias(light: .init(), threshold: threshold, search: max(1, UInt32(Double(searchLength) * frame.budget.sampleScale)), encoded: 0)
        return EffectDraw(record, picture: protection.map(FieldPicture.image), reach: .square(Float(record.search) * Float(frame.context.pixelLength)))
    }
}
