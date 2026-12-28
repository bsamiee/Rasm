internal import EffectsLayout
internal import Foundation
public import ImagingLayout
internal import MemberwiseInit
@unsafe @preconcurrency public import Metal
public import Rendering
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct BokehParticles: RenderedEffect {
    public var lights: Scatter = Scatter(spacing: 0.21, size: 0.033, density: 0.32, brightness: -1.05, evenness: 0.4, levels: 3, growth: 1.15, rise: 0.25)
    public var speed: Double = 0.007
    public var direction: Angle = .degrees(-40)
    public var pupil: Lens_pupil = Lens_pupil(blades: 6, rotation: .degrees(60), roundness: 1)
    public var rim: Double = 0.55
    public var rimWidth: Double = 0.22
    public var softness: Double = 0.25
    public var catEye: Double = 0.45
    public var primaryColor: Color = Color(.sRGBLinear, red: 1, green: 0.46, blue: 0.09)
    public var secondaryColor: Color = Color(.sRGBLinear, red: 0.16, green: 0.52, blue: 1)
    public var depth: Double = 2.6
    public var variation: Double = 0.85
    public var focus: Double = 1
    public var defocus: Double = 0.018
    public var fringe: Double = 0.05

    public var drivers: EffectDriver { lights.drivers.union(speed == 0 ? [] : .clock) }
    public var authoredColors: Set<Color> { [primaryColor, secondaryColor] }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        EffectDraw(
            ProceduralFunction.population, field(at: frame.context.time), colors: [frame.context.resolveRGBA(primaryColor), frame.context.resolveRGBA(secondaryColor), .zero],
            images: lights.pictures(in: frame.bounds.size), reach: lights.needsLight ? frame.bounds.size : .zero)
    }

    private func field(at time: Double) -> shader_population_field {
        let layers = speed == 0 || variation <= 0 || depth <= 1 ? 1 : 4
        var placed = lights
        (placed.layers, placed.recession) = (layers, pow(max(1, depth), 1 / Double(layers)))
        let lens = population_lens(
            iris: pupil.closed().iris, defocus: Float(max(0, defocus)), focus: Float(pow(max(1, depth), -focus)), spread: Float(pow(max(1, depth), max(0, variation) / Double(layers))),
            fringe: Float(fringe), clipping: Float(min(max(catEye, 0), 1)), rim: Float(max(0, rim)), rim_width: Float(min(max(rimWidth, 0), 1)))
        let travel = SIMD2<Float>(Float(cos(direction.radians)), Float(sin(direction.radians))) * Float(time * speed)
        return shader_population_field(
            elements: placed.record(at: time, travel: travel, stream: shader_population_field.self), clusters: .init(), cluster: .init(),
            sprite: population_sprite(lens: lens, softness: Float(min(max(0, softness), 1)), additivity: layers == 1 ? 1 : 0, colors: 2))
    }

    public func encode(_ textures: EffectTextures, in frame: EffectFrame, into graph: inout PassGraph) throws(RenderingError) {
        let source = try textures.content()
        try GeneratedLayer.encode(
            Self.self, population: field(at: frame.context.time), outline: Data(), colors: [frame.context.resolveRGBA(primaryColor), frame.context.resolveRGBA(secondaryColor), .zero],
            pictures: textures.picture, over: source, into: textures.destination, context: frame.context, session: textures.session, graph: &graph)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == BokehParticles { public static var bokehParticles: Self { Self() } }
