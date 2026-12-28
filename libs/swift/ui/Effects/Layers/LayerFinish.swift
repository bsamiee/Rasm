public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct LayerFoil: Equatable, Sendable {
    public var foil: effect_layer_foil = .embossed
    public var center: LayerPosition = .fixed(.center)
    public var span: EffectLength = .share(1)
    public var turnsPerSecond: Double = 0
}

@DefaultedCodable @MemberwiseInit(.public) public struct LayerFlakes: Equatable, Sendable {
    public var scatter: Scatter = .flakes
    public var flake: effect_layer_flake = .flash
    public var color: EffectColor = .white
}

@DefaultedCodable @MemberwiseInit(.public) public struct SpecularSweep: DrawnEffect {
    public var angle: Angle = .degrees(35)
    public var progress: CGFloat? = nil
    public var width: CGFloat = 0.18
    public var intensity: CGFloat = 0.6
    public var tint: EffectColor = .white
    public var sweepsPerSecond: Double = 0.45
    public var pause: Double = 0

    public var drivers: EffectDriver { progress == nil && sweepsPerSecond != 0 ? .clock : [] }
    public var authoredColors: [EffectColor] { [tint] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let duty = 1 / (1 + abs(sweepsPerSecond) * max(0, pause))
        let phase = duty > 0 ? min(1, frame.context.cycle(abs(sweepsPerSecond) * duty) / duty) : 0
        let travelled = progress ?? CGFloat(sweepsPerSecond >= 0 ? phase : 1 - phase)
        let light = tint.sRGB(in: frame.context)
        return EffectDraw(effect_layer_sweep(color: light.shone(by: Float(max(0, intensity))), progress: Float(travelled), heading: angle.direction, width: Float(width)))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Scatter {
    public static let foilStars = Self(spacing: 0.025, size: 0.0012, density: 0.22, brightness: -2, levels: 3, rise: 0.65)
    public static let flakes = Self(spacing: 0.012, size: 0.0012, density: 0.32, brightness: -1, evenness: 0.3, levels: 3, growth: 0.3, rise: 0.55)
}

extension effect_foil_relief {
    public func deepened(_ depth: Float) -> Self {
        with { relief in (relief.waves, relief.crossed, relief.clouds, relief.facets, relief.tiled) = (waves * depth, crossed * depth, clouds * depth, facets * depth, tiled * depth) }
    }
}

extension SIMD4<Float> {
    internal func shone(by gain: Float) -> packed_float3 { packed_float3(gain * w * SIMD3(x, y, z)) }
}

// --- [RECORDS]

extension LayerFoil {
    internal var drivers: EffectDriver { center.drivers.union(turnsPerSecond != 0 && foil.strength > 0 ? .clock : []) }

    internal func record(in frame: EffectFrame) -> effect_layer_foil {
        let middle = center.point(in: frame.bounds.size, following: frame.context.interaction)
        return foil.with { foil in
            (foil.center, foil.span) = (SIMD2(Float(middle.x), Float(middle.y)), Float(max(frame.points(span), Double(frame.context.pixelLength))))
            foil.turn = Float(frame.context.cycle(turnsPerSecond, offset: Double(foil.turn)))
        }
    }
}

extension LayerFlakes {
    internal var drivers: EffectDriver { flake.strength > 0 ? scatter.drivers : [] }

    internal func record(in frame: EffectFrame) -> effect_layer_flake { flake.with { flake in flake.color = color.sRGB(in: frame.context).shone(by: 1) } }
}
