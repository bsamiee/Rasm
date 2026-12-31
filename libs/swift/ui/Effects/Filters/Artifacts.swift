internal import CoreGraphics
internal import Encoding
internal import ImagingLayout
internal import MemberwiseInit
public import Rendering

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Debanding: DrawnEffect {
    public var radius: EffectLength = .share(16 / 1080)
    public var threshold: Float = 2 / 255
    public var dither: Float = 1
    public var step: Float = 1 / 255

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = imaging_deband(radius: Float(min(frame.points(radius), max(frame.bounds.width, frame.bounds.height))), threshold: threshold, dither: dither, step: step)
        return EffectDraw(record, reach: .square(record.held.radius))
    }
}

@DefaultedCodable @MemberwiseInit(.public) public struct EdgeAntialias: DrawnEffect {
    public var threshold: Float = 0.06
    public var searchLength: UInt8 = 12
    public var protection: FieldPicture? = nil

    public var drivers: EffectDriver { protection?.drivers ?? [] }
    public var authoredColors: [EffectColor] { protection?.authoredColors ?? [] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let record = imaging_antialias(light: .init(), threshold: threshold, search: max(1, UInt32(Double(searchLength) * frame.budget.sampleScale)), encoded: 0)
        return EffectDraw(record, picture: protection?.holding(.data), reach: CGSize(Float(record.search) * frame.pixelSize.extent))
    }
}
