internal import EffectsLayout
internal import Foundation
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct FluidDust: DrawnEffect {
    public var motes: Scatter = Scatter(spacing: 0.034, size: 0.002, brightness: -2.6, levels: 3, growth: 0.45, rise: 0.8, parallax: 0.4, seed: 17)
    public var speed: Double = 0.02
    public var direction: Angle = .degrees(40)
    public var eddy: Double = 0.2
    public var turbulence: Double = 0.01
    public var tint: Color = Color(red: 1, green: 0.87, blue: 0.7)

    public var drivers: EffectDriver { motes.drivers.union(speed == 0 ? [] : .clock) }
    public var authoredColors: Set<Color> { [tint] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(frame.context.time * speed)
        let color = frame.context.resolveRGBA(tint)
        let record = field(at: frame.context.time, travel: travel)
        return EffectDraw(ProceduralFunction.population, record, colors: [color, color, .zero], images: motes.pictures(in: frame.bounds.size), reach: motes.needsLight ? frame.bounds.size : .zero)
    }

    private func field(at time: Double, travel: SIMD2<Float>) -> shader_population_field {
        shader_population_field(
            elements: motes.record(at: time, travel: travel, stream: shader_population_field.self), clusters: .init(), cluster: .init(),
            sprite: population_sprite(
                wind: population_wind(strength: Float(min(max(turbulence, 0), motes.spacing)), eddy: Float(max(0.001, eddy)), evolution: Float(time * speed / max(0.001, eddy))), softness: 1,
                additivity: 1, colors: 2))
    }

    public func encode(_ textures: EffectTextures, image: (any MTLTexture)?, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(frame.context.time * speed)
        let color = frame.context.resolveRGBA(tint)
        try GeneratedLayer.encode(
            Self.self, population: field(at: frame.context.time, travel: travel), outline: Data(), colors: [color, color, .zero], pictures: image, over: source, into: textures.destination, context: frame.context,
            session: textures.session, graph: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == FluidDust { public static var fluidDust: Self { Self() } }
