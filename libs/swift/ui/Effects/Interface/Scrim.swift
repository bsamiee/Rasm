public import Color
internal import ColorUI
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Scrim: DrawnEffect {
    @TaggedCodable(tag: "kind") public enum Measure: Equatable, Sendable {
        case content
        case picture(_ picture: FieldPicture, earlier: CGFloat = 0)
        case level(_ level: Double)
    }

    public var text: EffectColor
    public var contrast: Contrast = .text
    public var color: EffectColor? = nil
    public var opacity: ClosedRange<CGFloat> = 0...1
    public var outline: LayerOutline = .bounds
    public var feather: EffectLength = 0
    public var measure: Measure = .content
    public var spread: EffectLength = 6
    public var detail: CGFloat = 0.5
    public var knee: CGFloat = 0.2
    public var softening: CGFloat = 0

    private var luminance: FieldPicture? {
        switch measure {
        case .picture(let luminance, _): luminance
        case .content, .level: nil
        }
    }

    public var drivers: EffectDriver { outline.drivers.union(luminance?.drivers ?? []) }
    public var authoredColors: [EffectColor] { [text, color].compactMap(\.self) + outline.authoredColors + (luminance?.authoredColors ?? []) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let edge = outline.edge(in: frame)
        let isSolid = context.reduceTransparency && outline != .bounds
        let softening = context.reduceTransparency ? 1 : Float(softening)
        let ink = text.sRGB(in: context)
        let tint = color?.sRGB(in: context)
        let measured: (kind: effect_scrim_measure, picture: FieldPicture?, level: Double, history: CGFloat) =
            switch measure {
            case .content: (.content, nil, 0, 0)
            case .picture(let luminance, let earlier): (.picture, luminance.holding(.data), 0, earlier)
            case .level(let level): (.level, nil, level, 0)
            }
        let spread = measure == .content || softening > 0 ? frame.points(spread) : 0
        let strength = tint?.w ?? 1
        var record = effect_scrim()
        record.tint = tint.map { tint in packed_float3(simd_make_float3(tint)) } ?? effect_scrim_pole(ink)
        record.opacity = isSolid ? .one : strength * SIMD2(Float(opacity.lowerBound), Float(opacity.upperBound))
        (record.knee, record.detail, record.softening, record.spread) = (Float(knee), Float(detail), softening, Float(spread))
        (record.measure, record.level, record.history) = (measured.kind, Float(measured.level), Float(measured.history))
        (record.feather, record.shape) = (Float(frame.points(feather)), edge.shape)
        let ratio = contrast.promoted(for: Contrast.Preference(context.contrast)).wcag21 ?? 1
        let shown = [edge.picture, measured.picture].shared
        let held = record.held
        return EffectDraw(
            effect_scrim_legible(held, ink, Float(ratio)), payload: edge.rows(), picture: shown.picture, reach: .square(3 * held.spread), spread: .zero, refusal: edge.refusal ?? shown.refusal,
            refusals: record.refusals)
    }
}
