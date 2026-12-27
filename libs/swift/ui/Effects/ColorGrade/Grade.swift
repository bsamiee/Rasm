public import Color
public import EffectsLayout
internal import Foundation
internal import ImagingLayout
public import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension ColorGradeEffect {
    public struct Grade: ColorEffect {
        private let bytes: Data
        private let drawing: ColorDrawing

        public static func == (lhs: Self, rhs: Self) -> Bool { (lhs.bytes, lhs.drawing.function) == (rhs.bytes, rhs.drawing.function) && lhs.drawing.view.space == rhs.drawing.view.space }

        public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, in space: shader_working_space = .linear) {
            bytes = Data(elements: [record])
            drawing = ColorDrawing(Record.function, in: space, steps: [.init(record)])
        }

        public init(_ stock: FilmStock) {
            let table = ColorDrawing.Table(stock)
            bytes = stock.texels
            drawing = ColorDrawing(
                Film_parameters.function, in: .linear, steps: [.init(Film_parameters(), tables: [table]) { device throws(RenderingError) in try .film(table: EffectLibrary.table(table, on: device)) }])
        }

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing { drawing }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ColorGradeEffect.Grade {
    public static func exposure(stops: Double) -> Self { Self(Affine_parameters(simd_float3x3(diagonal: SIMD3(repeating: Float(exp2(stops)))))) }

    public static func channelMixer(
        red: SIMD3<Float> = SIMD3(1, 0, 0), green: SIMD3<Float> = SIMD3(0, 1, 0), blue: SIMD3<Float> = SIMD3(0, 0, 1), offset: SIMD3<Float> = .zero, preserveLuminance: Bool = false
    ) -> Self {
        let weights = Gamut.sRGB.luminanceWeights
        let correction = preserveLuminance ? weights - (red * weights.x + green * weights.y + blue * weights.z) : .zero
        let black = preserveLuminance ? offset - SIMD3(repeating: simd_dot(weights, offset)) : offset
        return Self(Affine_parameters(simd_float3x3(red + correction, green + correction, blue + correction).transpose, offset: black))
    }

    public static func whiteBalance(neutral: PerceptualColor) -> Self {
        let primaries = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let columns = primaries.map { primary in SIMD3<Float>(PerceptualColor(gamut: .sRGB, linear: primary).adapted(from: neutral).linear(.sRGB)) }
        return Self(Affine_parameters(simd_float3x3(columns)))
    }

    public static func cdl(slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: Float = 1, space: shader_working_space = .logarithmic) -> Self {
        let exponent = pointwiseMax(power, SIMD3(repeating: .leastNonzeroMagnitude))
        let weights = Gamut.sRGB.luminanceWeights
        let record = Cdl_parameters(
            forward: 1, clamps: 0, slope: .init(x: slope.x, y: slope.y, z: slope.z), offset: .init(x: offset.x, y: offset.y, z: offset.z), power: .init(x: exponent.x, y: exponent.y, z: exponent.z),
            saturation: min(max(saturation, 0), 3), luma: .init(x: weights.x, y: weights.y, z: weights.z))
        return Self(record, in: space)
    }

    public static func film(_ stock: FilmStock) -> Self { Self(stock) }
}
