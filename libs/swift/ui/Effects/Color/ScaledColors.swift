internal import ChartsLayout
public import CoreGraphics
internal import EffectsLayout
internal import Encoding
internal import ImagingLayout
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
public import ShadingLayout

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct ScaledColors: DrawnEffect {
    @TaggedCodable(tag: "kind") public enum Reading: Equatable, Sendable {
        case light(_ lane: field_lane)
        case stored(_ lane: field_lane)
        case distance(to: FieldPicture, by: ScaledColors.Match = .init())
        case lightness(to: FieldPicture, by: ScaledColors.Match = .init())
    }

    @DefaultedCodable @MemberwiseInit(.public) public struct Match: Equatable, Sendable {
        public var alignment: CGAffineTransform = .identity
        public var reach: Int = 0
    }

    @Init(label: "_") public var colors: ColorScale
    public var reading: Reading = .light(.luminance)

    public var drivers: EffectDriver { compared?.drivers ?? [] }
    public var authoredColors: [EffectColor] { colors.authoredColors + (compared?.authoredColors ?? []) }

    private var compared: FieldPicture? {
        switch reading {
        case .distance(let picture, _), .lightness(let picture, _): picture
        case .light, .stored: nil
        }
    }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (measure, lane, match): (effect_measure, field_lane, Match) =
            switch reading {
            case .light(let lane): (.light, lane, Match())
            case .stored(let lane): (.stored, lane, Match())
            case .distance(_, let match): (.distance, .x, match)
            case .lightness(_, let match): (.lightness, .x, match)
            }
        let affordable = Int(max(1, (Double(frame.reads()).squareRoot() - 1) / 2))
        let reach = UInt32(imaging_difference.held(Double(min(match.reach, affordable)), at: \.reach))
        let knots = colors.knots(in: frame.context)
        let record = unsafe effect_scaled(
            colors: field_response(of: knots, blend: colors.blend), scale: colors.scale, lines: colors.isolines(in: frame.context) ?? chart_isolines(), alignment: packed_float3x2(match.alignment),
            measure: measure, lane: lane, reach: reach, reserved: 0)
        return unsafe EffectDraw(
            record, payload: RecordRows(knots), picture: compared, reach: CGSize(width: frame.pixelSize.width * CGFloat(reach + 1), height: frame.pixelSize.height * CGFloat(reach + 1)), spread: .zero,
            refusal: colors.scale.transfer == .ranked ? .textureInputs : nil, refusals: colors.refusals + imaging_difference.refusals(of: Double(match.reach), at: \.reach))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension packed_float3x2 {
    fileprivate init(_ transform: CGAffineTransform) {
        self.init(rows: (SIMD2(Float(transform.a), Float(transform.b)), SIMD2(Float(transform.c), Float(transform.d)), SIMD2(Float(transform.tx), Float(transform.ty))))
    }
}
