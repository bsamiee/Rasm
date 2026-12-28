public import CoreGraphics
public import EffectsLayout
internal import MemberwiseInit
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct LayerRibs: Equatable, Sendable {
    public static let reeded: [field_section_corner] = []

    public static func shouldered(_ share: Float) -> [field_section_corner] {
        let width = min(max(share, 0), 1) / 2
        let top = [field_section_corner(place: width, height: 1, rounding: width / 2), field_section_corner(place: 1 - width, height: 1, rounding: width / 2)]
        return [field_section_corner(place: 0, height: 0, rounding: width / 2)] + (width < 0.5 ? top : Array(top.prefix(1)))
    }

    public static func prism(_ crest: Float = 0.5, rounding: Float = 0) -> [field_section_corner] {
        [field_section_corner(place: 0, height: 0, rounding: rounding), field_section_corner(place: min(max(crest, 0), 1), height: 1, rounding: rounding)]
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

@MemberwiseInit(.public) public struct LayerFace: Editable, Equatable, Sendable {
    public static let plain = Self()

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

// --- [FIGURES]

extension LayerFace {
    public static func ribbed(_ pitch: CGFloat, along: CGFloat = 0, depth: CGFloat, corners: [field_section_corner] = LayerRibs.reeded, turned angle: Angle = .zero) -> Self {
        Self(ribs: LayerRibs(pitch: CGSize(width: pitch, height: along), depth: depth, corners: corners, angle: angle))
    }

    public static func folded(_ pitch: CGFloat, along: CGFloat = 0, depth: CGFloat, turned angle: Angle = .zero, foldsPerSecond: SIMD2<Double> = .zero) -> Self {
        var swell = effect_layer_swell()
        (swell.pitch, swell.depth, swell.angle) = (SIMD2(Float(pitch), Float(along)), Float(depth), Float(angle.radians))
        return Self(swell: swell, foldsPerSecond: foldsPerSecond)
    }

    public static func brushed(_ pitch: CGFloat, along: CGFloat, depth: CGFloat, turned angle: Angle = .zero, seed: UInt32 = 0) -> Self {
        let octaves = metal_octaves_parameters(detail: 1, roughness: 0.5, lacunarity: 2, damping: 0, advection: 0, turn: 0)
        return Self(brushing: effect_layer_brushing(pitch: SIMD2(Float(pitch), Float(along)), depth: Float(depth), angle: Float(angle.radians), octaves: octaves, seed: seed))
    }

    public static func embossed(_ source: effect_layer_relief_source = .alpha, depth: CGFloat, softness: CGFloat = 0) -> Self {
        Self(relief: effect_layer_relief(source: source, depth: Float(depth), softness: Float(max(softness, 0))))
    }

    public static func beaded(
        _ size: CGFloat, share: Float = 0.3, grades: Int = 3, contact: Angle = .degrees(70), evenness: Float = 0.25, flow: CGFloat = 0, bare: Float = 0, life: Double = 0,
        passing: SIMD2<Float> = SIMD2(0.25, 0.1), seed: UInt32 = 0
    ) -> Self {
        let beading = effect_layer_beading(
            size: Float(max(size, 0)), share: min(max(share, 0), 1), grades: UInt32(min(max(grades, 1), 10)), contact: min(max(Float(contact.radians), 0.05), 1.5), evenness: min(max(evenness, 0), 1),
            flow: Float(max(flow, 0)), bare: min(max(bare, 0), 1), passing: life > 0 ? passing : .zero, age: 0, lives: 0, round: 0, seed: seed)
        return Self(beading: beading, livesPerSecond: life > 0 ? 1 / life : 0)
    }
}

extension field_section_corner: NativeRecord {}

extension effect_layer_swell: NativeRecord {}

extension effect_layer_brushing: NativeRecord {}

extension effect_layer_relief: NativeRecord {}

extension effect_layer_beading: NativeRecord {}

// --- [RECORDS]

extension LayerFace {
    internal var drivers: EffectDriver { foldsPerSecond != .zero || changesPerSecond != 0 || livesPerSecond != 0 ? .clock : [] }

    internal func record(in frame: EffectFrame, corners offset: Int) -> effect_layer_face {
        let context = frame.context
        let unit = Float(max(frame.points(span), 0))
        var (moved, brushing, relief, beading) = (swell, brushing, relief, lived(in: context))
        moved.phase = swell.phase + SIMD2(Float(context.cycle(foldsPerSecond.x)), Float(context.cycle(foldsPerSecond.y)))
        let change = Float(context.cycle(changesPerSecond))
        (moved.wide.turn, moved.narrow.turn) = (swell.wide.turn + change, swell.narrow.turn + change)
        (moved.pitch, moved.depth, moved.wide.reach, moved.narrow.reach) = (unit * swell.pitch, unit * swell.depth, unit * swell.wide.reach, unit * swell.narrow.reach)
        (brushing.pitch, brushing.depth, relief.depth, relief.softness) = (unit * brushing.pitch, unit * brushing.depth, unit * relief.depth, unit * relief.softness)
        (beading.size, beading.flow) = (unit * beading.size, unit * beading.flow)
        return unsafe effect_layer_face(pressing: ribs.record(corners: offset, spanning: unit), swell: moved, brushing: brushing, relief: relief, beading: beading)
    }

    private func lived(in context: EffectContext) -> effect_layer_beading {
        let rate = context.paced(livesPerSecond)
        let lives = context.time * rate
        let whole = lives.rounded(.down)
        var beading = beading
        beading.age += Float(lives - whole)
        beading.lives &+= UInt32(truncatingIfNeeded: Int64(exactly: whole) ?? 0)
        beading.round = context.round(of: rate) ?? beading.round
        return beading
    }
}

extension LayerRibs {
    fileprivate func record(corners offset: Int, spanning unit: Float) -> field_pressing {
        let rows = unsafe field_section_corner_rows(first: nil, count: UInt32(corners.count), offset: UInt32(offset))
        return unsafe field_pressing(
            corners: rows, pitch: unit * SIMD2(Float(max(pitch.width, 0)), Float(max(pitch.height, 0))), origin: unit * SIMD2(Float(origin.x), Float(origin.y)), turn: Float(angle.radians),
            depth: unit * Float(depth), fillet: unit * Float(max(fillet, 0)), crossing: min(max(crossing, 0), 2), alternation: min(max(alternation, 0), 1), skew: Float(skew.radians), path: 0)
    }
}
