internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FluidDust: DrawnEffect {
    public var motes: Scatter = Scatter(spacing: 0.034, size: 0.002, brightness: -2.6, levels: 3, growth: 0.45, rise: 0.8, parallax: 0.4, seed: 17)
    public var speed: Double = 0.02
    public var direction: Angle = .degrees(40)
    public var eddy: Double = 0.2
    public var turbulence: Double = 0.01
    public var tint: EffectColor = .stated(Color(red: 1, green: 0.87, blue: 0.7))

    public var drivers: EffectDriver { motes.drivers.union(speed == 0 ? [] : .clock) }
    public var authoredColors: [EffectColor] { [tint] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(frame.context.time * speed)
        let color = tint.displayP3(in: frame.context)
        let layer = layer(at: frame.context.time, travel: travel)
        return EffectDraw(
            layer, members: motes.members(at: \.population.elements), colors: [color, color, .zero], reach: .zero, refusal: frame.refusal(of: layer, by: effect_population_layer_fits))
    }

    private func layer(at time: Double, travel: SIMD2<Float>) -> effect_population_layer {
        effect_population_layer(
            population: metal_population_parameters(elements: motes.record(at: time, travel: travel, stream: "particle-field"), clusters: .init(), cluster: .init()),
            sprite: population_sprite(
                wind: population_wind(strength: Float(min(max(turbulence, 0), motes.spacing)), eddy: Float(max(0.001, eddy)), evolution: Float(time * speed / max(0.001, eddy))), softness: 1,
                additivity: 1, colors: 2), turn: 0, reserved: 0)
    }
}
