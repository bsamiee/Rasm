public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LayerRibs: Equatable, Sendable {
    public static let reeded: [field_section_corner] = []

    public static func shouldered(_ share: Float) -> [field_section_corner] {
        let width = min(max(share, 0), 1) / 2
        let top = [field_section_corner(place: width, height: 1, rounding: width / 2), field_section_corner(place: 1 - width, height: 1, rounding: width / 2)]
        return [field_section_corner(place: 0, height: 0, rounding: width / 2)] + (width < 0.5 ? top : Array(top.prefix(1)))
    }

    public static func prism(_ crest: Float = 0.5, rounding: Float = 0) -> [field_section_corner] {
        [field_section_corner(place: 0, height: 0, rounding: rounding), field_section_corner(place: crest, height: 1, rounding: rounding)]
    }

    public var pitch: CGSize = .zero
    public var depth: CGFloat = 0
    public var corners: [field_section_corner] = Self.reeded
    public var angle: Angle = .zero
    public var origin: CGPoint = .zero
    public var fillet: CGFloat = 0
    public var crossing: Float = 0
    public var alternation: Float = 0
    public var skew: Angle = .zero
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerFace: Editable, Equatable, Sendable {
    public var ribs: LayerRibs = LayerRibs()
    public var swell: effect_layer_swell = effect_layer_swell()
    public var brushing: effect_layer_brushing = effect_layer_brushing()
    public var relief: effect_layer_relief = effect_layer_relief()
    public var beading: effect_layer_beading = effect_layer_beading()
    public var span: EffectLength = 1
    public var foldsPerSecond: SIMD2<Double> = .zero
    public var changesPerSecond: Double = 0
    public var livesPerSecond: Double = 0
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension LayerFace {
    internal var drivers: EffectDriver { foldsPerSecond != .zero || changesPerSecond != 0 || livesPerSecond != 0 ? .clock : [] }

    @unsafe internal func record(in frame: EffectFrame) -> effect_layer_face {
        let (context, unit) = (frame.context, Float(frame.points(span)))
        let (change, rate) = (Float(context.cycle(changesPerSecond)), context.paced(livesPerSecond))
        let lives = context.time * rate + Double(beading.age)
        let whole = lives.rounded(.down)
        let moved = swell.with { swell in
            swell.phase += SIMD2(Float(context.cycle(foldsPerSecond.x)), Float(context.cycle(foldsPerSecond.y)))
            (swell.wide.turn, swell.narrow.turn) = (swell.wide.turn + change, swell.narrow.turn + change)
            (swell.pitch, swell.depth, swell.wide.reach, swell.narrow.reach) = (unit * swell.pitch, unit * swell.depth, unit * swell.wide.reach, unit * swell.narrow.reach)
        }
        let grooved = brushing.with { brushing in (brushing.pitch, brushing.depth) = (unit * brushing.pitch, unit * brushing.depth) }
        let raised = relief.with { relief in (relief.depth, relief.softness) = (unit * relief.depth, unit * relief.softness) }
        let strewn = beading.with { beading in
            (beading.size, beading.flow, beading.age) = (unit * beading.size, unit * beading.flow, Float(lives - whole))
            (beading.lives, beading.round) = (beading.lives &+ UInt32(truncatingIfNeeded: Int64(exactly: whole) ?? 0), context.round(of: rate) ?? beading.round)
        }
        return unsafe effect_layer_face(pressing: ribs.record(spanning: unit), swell: moved, brushing: grooved, relief: raised, beading: strewn)
    }
}

extension LayerRibs {
    @unsafe fileprivate func record(spanning unit: Float) -> field_pressing {
        unsafe field_pressing(
            corners: field_section_corner_rows(), pitch: unit * SIMD2(Float(pitch.width), Float(pitch.height)), origin: unit * SIMD2(Float(origin.x), Float(origin.y)), turn: Float(angle.radians),
            depth: unit * Float(depth), fillet: unit * Float(fillet), crossing: crossing, alternation: alternation, skew: Float(skew.radians), path: 0)
    }
}
