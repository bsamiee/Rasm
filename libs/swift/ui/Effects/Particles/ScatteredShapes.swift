public import CoreGraphics
internal import Darwin
internal import EffectsLayout
internal import Foundation
public import Interface
internal import MemberwiseInit
internal import Rendering
internal import ShadingLayout
public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct ScatteredShapes: DrawnEffect {
    private static let stream = "shapes"

    public var shapes: Scatter = Scatter(spacing: 0.16, size: 0.06, density: 0.6, evenness: 0.5, levels: 2, growth: 0.6)
    public var turn: Angle = .zero
    public var sides: CGSize = CGSize(width: 0.7, height: 0.7)
    public var cornerRadius: CGFloat = 0.045
    public var cornerSmoothness: CGFloat = 0
    public var fillOpacity: CGFloat = 1
    public var rimWidth: CGFloat = 0.003
    public var primaryColor: EffectColor = .theme(\.accent)
    public var secondaryColor: EffectColor = .theme(\.selection)
    public var rimColor: EffectColor? = nil
    public var edgeRoughness: CGFloat = 0
    public var edgeFrequency: Float = 2.5
    public var edgeOctaves: Double = 15
    public var edgeSeed: UInt32 = 0

    public var drivers: EffectDriver { shapes.drivers }
    public var authoredColors: [EffectColor] { [primaryColor, secondaryColor, rimColor].compactMap(\.self) }

    public func draw(in frame: EffectFrame) -> EffectDraw {
        let half = SIMD2(Float(sides.width.unit), Float(sides.height.unit))
        let outline = metal_field_instruction_parameters(operation: .box, frame: .identity, first: SIMD4(half.x, half.y, Float(max(0, cornerRadius)), Float(cornerSmoothness.unit)), second: .zero)
        let rim = Float(max(0, rimWidth))
        let length = 1 / CGFloat(max(edgeFrequency, .leastNormalMagnitude))
        let edge = Noise(octaves: Octaves(detail: Float(edgeOctaves - 1)), dimensions: 2).layout(
            cell: CGSize(width: length, height: length), time: 0, seed: metal_seed_parameters(seed: edgeSeed, stream: Self.stream))
        let style = population_style(
            edge: edge, band: Float(frame.context.pixelLength) / max(1, frame.bounds.size.extent.min()), outline_offset: -rim / 2, outline_width: rim, roughness: Float(max(0, edgeRoughness)),
            inverted: 0)
        let layer = effect_population_layer(
            population: metal_population_parameters(elements: shapes.record(at: frame.context.time, stream: Self.stream), clusters: .init(), cluster: .init()),
            sprite: population_sprite(program: metal_field_program_parameters(count: 1, depth: 1), style: style, radius: hypot(half.x, half.y), colors: 2),
            turn: Float(remainder(turn.radians, 2 * .pi)), reserved: 0)
        let inks = [primaryColor.opacity(fillOpacity.unit), secondaryColor.opacity(fillOpacity.unit), rimColor ?? primaryColor]
        let stride = MemoryLayout<metal_step_header>.stride + RecordArena.aligned(MemoryLayout<metal_field_instruction_parameters>.size)
        return EffectDraw(
            layer, members: shapes.members(at: \.population.elements), payload: RecordRows([metal_step_header(stride: UInt32(stride), reserved: (0, 0, 0))]) + RecordRows([outline]),
            colors: inks.map { ink in ink.displayP3(in: frame.context) }, reach: .zero, refusal: frame.refusal(of: layer, by: effect_population_layer_fits))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

// --- [SPRITES]

extension metal_packed_float3x2 { internal static let identity = Self(rows: (SIMD2(1, 0), SIMD2(0, 1), .zero)) }

extension population_sprite {
    internal init(
        program: metal_field_program_parameters = .init(), style: population_style = .init(), lens: population_lens = .init(), wind: population_wind = .init(), radius: Float = 1, softness: Float = 0,
        thinness: Float = 0.04, additivity: Float = 0, crowding: Float = 0, colors: UInt32
    ) {
        self.init(
            frame: .identity, within: .identity, extent: .zero, program: program, style: style, lens: lens, wind: wind, radius: radius, softness: softness, thinness: thinness, additivity: additivity,
            crowding: crowding, colors: colors, whole: 0)
    }
}
