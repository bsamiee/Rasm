public import Color
internal import Containers
public import CoreGraphics
public import EffectsLayout
internal import Encoding
internal import ImagingLayout
internal import MemberwiseInit
internal import ParametersLayout
public import Rendering
public import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@DefaultedCodable @MemberwiseInit(.public) public struct Population: DrawnEffect {
    private static let stream = "population"

    @Init(label: "_") public var elements: Scatter
    public var sprite: effect_population_sprite = .disc
    public var outline: field_figure? = nil
    public var speed: Double = 0
    public var direction: Angle = .zero
    public var turn: Angle = .zero
    public var colors: [EffectColor] = [.theme(.accent), .theme(.selected)]
    public var rim: EffectColor? = nil

    public var drivers: EffectDriver { elements.drivers.union(speed == 0 ? [] : .clock) }
    private var palette: [EffectColor] { colors + [rim ?? colors.first ?? .clear] }
    public var authoredColors: [EffectColor] { palette + elements.authoredColors }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let time = frame.context.time
        var drawn = sprite
        drawn.wind.evolution = sprite.wind.eddy > 0 ? Float(time * speed) / sprite.wind.eddy : 0
        drawn.wind.strength = min(sprite.wind.strength, Float(elements.spacing))
        drawn.style.band = effect_pixel_share(packed_float2(frame.bounds.size), frame.texel)
        drawn.crowding = elements.density.control == nil ? sprite.crowding : 0
        let shape = outline?.shape
        (drawn.program, drawn.radius) = shape.map { shape in (field_program(count: 1, depth: 1), hypot(shape.first.x, shape.first.y)) } ?? (field_program(), 1)
        let moving = elements.record(at: time, travel: direction.direction * Float(time * speed), stream: Self.stream)
        let population = effect_population_scatter(elements: moving, clusters: .init(), cluster: .init())
        let angle = Float(remainder(turn.radians, 2 * Double.pi))
        do throws(RenderingError) {
            drawn.colors = try UInt32(whole: colors.count, at: "colors")
            let layer = effect_population_layer(population: population, sprite: drawn, turn: angle, reserved: 0, stream_window: .init(), cluster_window: .init())
            let record = AuthoredRecord(layer, elements.members(at: \.population.elements))
            let outlined = try shape.map { shape throws(RenderingError) in record.followed(by: try .step([AuthoredRecord(shape)])) }
            return EffectDraw(
                authored: outlined ?? record, palette: palette.map { ink in ink.resolved(in: frame.context) }, reach: .zero, refusal: frame.refusal(of: layer, by: unsafe effect_population_layer_fits))
        } catch { return EffectDraw.unchanged.refused(by: error) }
    }
}

extension Population {
    public static func rectangles(
        _ elements: Scatter = Scatter(spacing: 0.16, size: 0.06, density: 0.6, evenness: 0.5, levels: 2, growth: 0.6), sides: CGSize = CGSize(width: 0.7, height: 0.7), corner: Float = 0.045,
        smoothness: Float = 0, rim: Float = 0.003
    ) -> Self {
        let outline = field_instruction(operation: .box, frame: .identity, first: SIMD4(Float(sides.width), Float(sides.height), corner, smoothness), second: .zero)
        return Self(elements, sprite: .disc.with { sprite in (sprite.style.outline_offset, sprite.style.outline_width) = (-rim / 2, rim) }, outline: field_figure(shape: outline, carried: 0))
    }

    public func receding(to depth: Double, varying variation: Double = 0.85, focused share: Double = 1, layers count: Int = 4) -> Self {
        let far = max(1, depth)
        let layers = speed == 0 || variation <= 0 || far == 1 ? 1 : Int(shading_scatter_settings.held(Double(max(count, 1)), at: \.layers))
        return with { population in
            (population.elements.layers, population.elements.recession) = (layers, pow(far, 1 / Double(layers)))
            (population.sprite.lens.focus, population.sprite.lens.spread) = (Float(pow(far, -share)), Float(pow(far, max(0, variation) / Double(layers))))
            population.sprite.additivity = layers == 1 ? 1 : 0
        }
    }

    public func edged(by roughness: Float, everyLength length: CGFloat = 0.4, octaves: Octaves = Octaves(detail: 14), seed: UInt32 = 0) -> Self {
        with { population in
            population.sprite.style.edge = Noise(octaves: octaves, dimensions: 2).layout(
                cell: CGSize(width: length, height: length), time: 0, seed: shading_random_seed(seed: seed, stream: Self.stream))
            population.sprite.style.roughness = roughness
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension effect_population_sprite {
    public static let disc = Self(program: .init(), style: .init(), lens: .init(), wind: .init(), radius: 1, softness: 0, thinness: 0.04, additivity: 0, crowding: 0, colors: 0, whole: 0)
}

extension SurfaceEffect where Self == Population {
    public static var bokeh: Self {
        let pupil = imaging_lens_pupil(blades: 6, rotation: .degrees(60), roundness: 1).closed()
        let lens = effect_population_lens(bokeh: effect_bokeh(iris: pupil.iris, fringe: 0.05, clipping: 0.45, rim: 0.55, rim_width: 0.22), defocus: 0.018, focus: 1, spread: 1)
        return Self(
            Scatter(spacing: 0.21, size: 0.033, density: 0.32, brightness: -1.05, evenness: 0.4, levels: 3, growth: 1.15, rise: 0.25),
            sprite: .disc.with { sprite in (sprite.lens, sprite.softness) = (lens, 0.25) }, speed: 0.007, direction: .degrees(-40),
            colors: [.light(SIMD4(1, 0.46, 0.09, 1)), .light(SIMD4(0.16, 0.52, 1, 1))]
        ).receding(to: 2.6)
    }

    public static var dust: Self {
        Self(
            Scatter(spacing: 0.034, size: 0.002, brightness: -2.6, levels: 3, growth: 0.45, rise: 0.8, parallax: 0.4, seed: 17),
            sprite: .disc.with { sprite in (sprite.wind, sprite.softness, sprite.additivity) = (effect_population_wind(strength: 0.01, eddy: 0.2, evolution: 0), 1, 1) }, speed: 0.02,
            direction: .degrees(40), colors: [.stated(Color(red: 1, green: 0.87, blue: 0.7))])
    }
}
