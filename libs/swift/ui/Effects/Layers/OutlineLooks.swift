public import CoreGraphics
internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct NeonTube: DrawnEffect {
    @MemberwiseInit(.public) public struct Glow: Equatable, Sendable {
        public var color: Color
        public var strength: Float = 1
        public var radius: EffectLength
        public var ending: Float = 6
    }

    @MemberwiseInit(.public) public struct Break: Equatable, Sendable {
        public var center: LayerPosition
        public var radius: EffectLength
    }

    public var outline: LayerOutline = .rounded()
    public var gas: Color = Color(.displayP3, red: 1, green: 0.25, blue: 0.55, opacity: 0.85)
    public var core: Color = Color(.displayP3, red: 1, green: 0.95, blue: 0.9)
    public var glass: Color = Color(white: 0.6, opacity: 0.35)
    public var gain: Float = 1.8
    public var bloom: Glow = Glow(color: Color(.displayP3, red: 0.95, green: 0.15, blue: 0.45), strength: 0.6, radius: 8)
    public var wall: Glow? = nil
    public var wallOffset: CGVector = CGVector(dx: 4, dy: 4)
    public var place: EffectLength = 0
    public var width: EffectLength = 5
    public var coreShare: Float = 0.65
    public var falloff: Float = 2
    public var power: Float = 1
    public var flicker: Float = 0
    public var flickersPerSecond: Double = 24
    public var breaks: [Break] = []
    public var bloomAtBreak: Float = 0.55
    public var glare: Float = 1.15
    public var seed: UInt32 = 0

    public var drivers: EffectDriver {
        breaks.reduce(outline.drivers.union(flicker > 0 && flickersPerSecond != 0 ? .clock : [])) { held, gap in held.union(gap.center.drivers) }
    }
    public var authoredColors: Set<Color> { .stated(gas, core, glass, bloom.color, wall?.color) }
    public var withoutFlashes: Self { with { tube in tube.flicker = 0 } }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let context = frame.context
        let edge = outline.edge(in: frame)
        let gaps = breaks.prefix(Int(effect_layer_most_tube_breaks)).map { gap in
            let center = gap.center.point(in: frame.bounds.size, following: context.interaction)
            return effect_layer_tube_break(center: SIMD2(Float(center.x), Float(center.y)), radius: Float(max(frame.points(gap.radius), 0)))
        }
        let lit = { (color: Color) in context.resolveLinearSRGB(color) * SIMD4(gain, gain, gain, 1) }
        let (shed, returned) = (bloom.record(in: frame), wall?.record(in: frame) ?? (.zero, .zero))
        let flickers = (context.time * flickersPerSecond).truncatingRemainder(dividingBy: Double(UInt16.max) + 1)
        let record = effect_layer_tube(
            gas: lit(gas), core: lit(core), glass: context.resolveLinearSRGB(glass), bloom: packed_float3(shed.light), wall: packed_float3(returned.light), bloom_reach: shed.reach,
            wall_reach: returned.reach, wall_offset: SIMD2(Float(wallOffset.dx), Float(wallOffset.dy)), place: Float(frame.points(place)), width: Float(max(frame.points(width), 0)),
            core_width: coreShare.unit, falloff: max(falloff, 0), power: max(power, 0), flicker: flicker.unit, flickers: flickers.isFinite ? Float(flickers) : 0,
            left: bloomAtBreak.unit, glare: max(glare, 0), source: edge.source, flow: Float(edge.flow), regions: UInt32(edge.regions.count), breaks: UInt32(gaps.count), seed: seed,
            reserved: (0, 0))
        return EffectDraw(
            record, payload: edge.rows(followedBy: Data(elements: gaps)), picture: edge.image.map(FieldPicture.image), reach: .zero,
            spread: .square(max(effect_layer_tube_spread(record), 0)))
    }
}

@MemberwiseInit(.public) public struct BledInk: DrawnEffect {
    public var outline: LayerOutline = .rounded()
    public var color: Color = Color(.displayP3, red: 0.1, green: 0.1, blue: 0.14)
    public var fibers: Angle = .zero
    public var fiber: EffectLength = 4
    public var stretch: Float = 3
    public var spread: EffectLength = 1.5
    public var stroke: EffectLength = 2
    public var share: Float = 0.45
    public var age: CGFloat = 1
    public var density: Float = 0.85
    public var response: Float = 0.5
    public var settled: Float = 0.65
    public var grain: Float = 0.35
    public var depletion: Float = 0.2
    public var seed: UInt32 = 0

    public var drivers: EffectDriver { outline.drivers }
    public var authoredColors: Set<Color> { [color] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let edge = outline.edge(in: frame)
        let record = effect_layer_bleed(
            color: frame.context.resolveLinearSRGB(color), heading: fibers.direction, fiber: Float(max(frame.points(fiber), 0x1p-10)), length: max(stretch, 1),
            spread: Float(max(frame.points(spread), 0)), stroke: Float(max(frame.points(stroke), 0)), share: max(share, 0), age: Float(age).unit, density: density.unit, response: response.unit,
            settled: settled.unit, grain: max(grain, 0), depletion: max(depletion, 0), source: edge.source, flow: Float(edge.flow), regions: UInt32(edge.regions.count), seed: seed,
            reserved: (0, 0, 0))
        return EffectDraw(record, payload: edge.rows(), picture: edge.image.map(FieldPicture.image), reach: .zero, spread: .square(effect_layer_bleed_reach(record)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension NeonTube.Glow {
    fileprivate func record(in frame: EffectFrame) -> (light: SIMD3<Float>, reach: SIMD2<Float>) {
        let light = frame.context.resolveLinearSRGB(color)
        return (SIMD3(light.x, light.y, light.z) * (light.w * max(strength, 0)), SIMD2(Float(max(frame.points(radius), 0)), max(ending, 0)))
    }
}

extension SurfaceEffect where Self == NeonTube { public static var neon: Self { Self() } }

extension SurfaceEffect where Self == BledInk { public static var bledInk: Self { Self() } }
