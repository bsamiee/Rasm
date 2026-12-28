public import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import Foundation
internal import ImagingLayout
internal import Interface
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ScatteredShapes: DrawnEffect {
    public var shapes: Scatter = Scatter(spacing: 0.16, size: 0.06, density: 0.6, evenness: 0.5, levels: 2, growth: 0.6)
    public var sides: CGSize = CGSize(width: 0.7, height: 0.7)
    public var cornerRadius: CGFloat = 0.045
    public var cornerSmoothness: CGFloat = 0
    public var fillOpacity: CGFloat = 1
    public var rimWidth: CGFloat = 0.003
    public var primaryColor: Color? = nil
    public var secondaryColor: Color? = nil
    public var rimColor: Color? = nil
    public var edgeRoughness: CGFloat = 0
    public var edgeFrequency: Float = 2.5
    public var edgeOctaves: Double = 15
    public var edgeSeed: UInt32 = 0

    public var drivers: EffectDriver { shapes.drivers }
    public var authoredColors: Set<Color> { .stated(primaryColor, secondaryColor, rimColor) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let half = SIMD2(Float(sides.width.unit), Float(sides.height.unit))
        let outline = metal_field_instruction_parameters(
            operation: .box, frame: .identity, first: SIMD4(half.x, half.y, Float(max(0, cornerRadius)), Float(cornerSmoothness.unit)), second: .zero)
        let rim = Float(max(0, rimWidth))
        let style = Shape_layer(
            frame: .identity, gate: .field(octaves: edgeOctaves), seed: metal_seed_parameters(seed: Int32(bitPattern: edgeSeed), draw: 0, stream: Shape_layer.self),
            band: Float(frame.context.pixelLength) / max(1, frame.bounds.size.extent.min()), outline_offset: -rim / 2, outline_width: rim, roughness: Float(max(0, edgeRoughness)), inverted: 0,
            roughness_frequency: max(0, edgeFrequency))
        let layer = effect_population_layer(
            population: metal_population_parameters(elements: shapes.record(at: frame.context.time, stream: Self.self), clusters: .init(), cluster: .init()),
            sprite: population_sprite(program: metal_field_program_parameters(count: 1, depth: 1), style: style, radius: hypot(half.x, half.y), colors: 2))
        let colors = [
            frame.context.resolveColor(primaryColor, fallback: \.accent, opacity: fillOpacity.unit), frame.context.resolveColor(secondaryColor, fallback: \.selection, opacity: fillOpacity.unit),
            frame.context.resolveColor(rimColor ?? primaryColor, fallback: \.accent)
        ]
        return EffectDraw(layer, members: shapes.members(at: \.population.elements), payload: Data(step: outline), colors: colors, reach: .zero)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ScatteredShapes { public static var scatteredShapes: Self { Self() } }

// --- [SPRITES]

extension metal_packed_float3x2 { internal static let identity = Self(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero)) }

extension population_sprite {
    internal init(
        program: metal_field_program_parameters = .init(), style: Shape_layer = .init(), lens: population_lens = .init(), wind: population_wind = .init(), radius: Float = 1, softness: Float = 0,
        thinness: Float = 0.04, additivity: Float = 0, crowding: Float = 0, colors: UInt32
    ) {
        self.init(
            frame: .identity, within: .identity, extent: .zero, program: program, style: style, lens: lens, wind: wind, radius: radius, softness: softness, thinness: thinness, additivity: additivity,
            crowding: crowding, colors: colors, whole: 0)
    }
}

extension metal_noise_source_parameters {
    static func field(octaves: Double, scale: CGFloat = 1, evolution: Double = 0, roughness: Float = 0.5) -> Self {
        let size = max(scale, 0.001)
        let noise = Noise(octaves: .init(detail: Float(octaves - 1), roughness: roughness))
        return noise.layout(cell: CGSize(width: size, height: size), rise: 0, evolution: evolution, time: 1)
    }
}
