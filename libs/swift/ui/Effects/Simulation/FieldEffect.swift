internal import CoreGraphics
internal import EffectsLayout
internal import ImagingLayout
internal import Rendering
internal import ShadingLayout
internal import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

internal enum ProceduralFunction: String, EffectFunction {
    case starfield
    case lightning
    case patternGrid = "pattern_grid"
    case shape
    case population = "population_field"
    case alphaOutline = "alpha_outline"

    var usage: Shader.UsageType {
        switch self {
        case .starfield, .population, .alphaOutline: .layerEffect
        case .lightning, .patternGrid, .shape: .colorEffect
        }
    }

    var dithersColor: Bool { self == .starfield }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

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
