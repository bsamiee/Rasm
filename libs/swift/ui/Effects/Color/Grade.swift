public import Color
public import EffectsLayout
internal import Foundation
public import Imaging
internal import ImagingLayout
public import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

extension ColorGradeEffect {
    public struct Grade: ColorEffect {
        private let drawing: ColorDrawing

        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.drawing.function == rhs.drawing.function && lhs.drawing.view.space == rhs.drawing.view.space
                && lhs.drawing.steps.elementsEqual(rhs.drawing.steps) { left, right in left.bytes == right.bytes }
        }

        public init<Record: ColorRecord & BitwiseCopyable>(_ record: Record, in space: shader_working_space = .linear) throws(RenderingError) {
            try RenderingError.require(ColorDrawing.Function.grades.contains { $0 == Record.self }, .effectCase)
            let selfContained =
                switch record {
                case let channels as Channels_parameters:
                    channels.source.handle == 0
                        && [channels.red, channels.green, channels.blue, channels.alpha].allSatisfy { $0.rawValue <= Channel_source_code.channel_source_code_source_alpha.rawValue }
                case let curve as Tone_curve_drago_parameters: curve.statistic.handle == 0
                case let curve as Tone_curve_reinhard_extended_parameters: curve.statistic.handle == 0
                case let curve as Tone_curve_hable_parameters: curve.statistic.handle == 0
                default: true
                }
            try RenderingError.require(selfContained, .parameters)
            self.init(single: record, in: space)
        }

        fileprivate init<Record: ColorRecord & BitwiseCopyable>(single record: Record, in space: shader_working_space = .linear) {
            drawing = ColorDrawing(Record.function, in: space, steps: [.init(record)])
        }

        public init(_ stock: FilmStock) {
            let table = ColorDrawing.Table(stock)
            drawing = ColorDrawing(
                Film_parameters.function, in: .linear, steps: [.init(Film_parameters(), tables: [table]) { device throws(RenderingError) in try .film(table: EffectLibrary.table(table, on: device)) }])
        }

        public func drawing(in _: CGSize, context _: EffectContext) -> ColorDrawing { drawing }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ColorGradeEffect.Grade {
    public static func exposure(stops: Double) -> Self { Self(single: Affine_parameters(simd_float3x3(diagonal: SIMD3(repeating: Float(exp2(stops)))))) }

    public static func channelMixer(
        red: SIMD3<Float> = SIMD3(1, 0, 0), green: SIMD3<Float> = SIMD3(0, 1, 0), blue: SIMD3<Float> = SIMD3(0, 0, 1), offset: SIMD3<Float> = .zero, preserveLuminance: Bool = false
    ) -> Self {
        let weights = Gamut.sRGB.luminanceWeights
        let correction = preserveLuminance ? weights - (red * weights.x + green * weights.y + blue * weights.z) : .zero
        let black = preserveLuminance ? offset - SIMD3(repeating: simd_dot(weights, offset)) : offset
        return Self(single: Affine_parameters(simd_float3x3(red + correction, green + correction, blue + correction).transpose, offset: black))
    }

    public static func whiteBalance(neutral: PerceptualColor) -> Self {
        let primaries = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let columns = primaries.map { primary in SIMD3<Float>(PerceptualColor(gamut: .sRGB, linear: primary).adapted(from: neutral).linear(.sRGB)) }
        return Self(single: Affine_parameters(simd_float3x3(columns)))
    }

    public static func cdl(slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: Float = 1, space: shader_working_space = .logarithmic) -> Self {
        let exponent = pointwiseMax(power, SIMD3(repeating: .leastNonzeroMagnitude))
        let record = Cdl_parameters(
            forward: 1, clamps: 0, slope: .init(slope), offset: .init(offset), power: .init(exponent), saturation: min(max(saturation, 0), 3), luma: .init(Gamut.sRGB.luminanceWeights))
        return Self(single: record, in: space)
    }

    public static func film(_ stock: FilmStock) -> Self { Self(stock) }
}
