internal import ChartsLayout
public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import MemberwiseInit
internal import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ScaledColors: DrawnEffect {
    public enum Reading: Equatable, Sendable {
        case light(field_lane)
        case stored(field_lane)
        case distance(to: Image, by: Match = Match())
        case lightness(to: Image, by: Match = Match())
    }

    @MemberwiseInit(.public) public struct Match: Equatable, Sendable {
        public var alignment: CGAffineTransform = .identity
        public var reach: Int = 0
    }

    @Init(label: "_") public var colors: ColorScale
    public var reading: Reading = .light(.luminance)

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let (measure, lane, picture, match): (effect_measure, field_lane, Image?, Match) =
            switch reading {
            case .light(let lane): (.light, lane, nil, Match())
            case .stored(let lane): (.stored, lane, nil, Match())
            case .distance(let picture, let match): (.distance, .x, picture, match)
            case .lightness(let picture, let match): (.lightness, .x, picture, match)
            }
        let affordable = UInt32(max(1, (Double(frame.reads()).squareRoot() - 1) / 2))
        let reach = min(UInt32(clamping: match.reach), affordable, UInt32(imaging_difference_most_reach))
        let knots = colors.knots
        let record = effect_scaled(
            colors: field_response(of: knots, blend: colors.blend), scale: colors.scale, lines: colors.lines ?? chart_isolines(), alignment: metal_packed_float3x2(match.alignment), measure: measure,
            lane: lane, reach: reach, reserved: 0)
        return EffectDraw(
            InlineFunction.scaled, record, payload: Data(elements: knots), images: [picture], reach: .square(Float(reach + 1) * Float(frame.context.pixelLength)), spread: .zero,
            inlineFailure: colors.scale.transfer == .ranked ? .textureInputs : nil)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension field_response {
    init(of knots: [field_knot], blend: field_blend) { self = unsafe Self(knots: field_knot_rows(first: nil, count: UInt32(knots.count), offset: 0), blend: blend, measure: .value) }
}

extension metal_packed_float3x2 {
    fileprivate init(_ transform: CGAffineTransform) {
        self.init(rows: (SIMD2(Float(transform.a), Float(transform.b)), SIMD2(Float(transform.c), Float(transform.d)), SIMD2(Float(transform.tx), Float(transform.ty))))
    }
}
