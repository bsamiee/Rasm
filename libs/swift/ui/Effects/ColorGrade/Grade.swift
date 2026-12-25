public import Color
public import EffectsLayout
internal import Foundation
public import ImagingLayout
public import Rendering
internal import ShadingLayout
internal import SwiftUI
internal import simd

// --- [TYPES] ---------------------------------------------------------------------------

public protocol GradeRecord: ColorRecord {}

internal struct GradeFunction: EffectFunction, Equatable {
    static let allCases: [Self] = [
        Self(AffineColorParameters.self), Self(ColorRangeParameters.self), Self(CDLParameters.self), Self(LogParameters.self), Self(ExponentParameters.self), Self(GammaTransferParameters.self),
        Self(PQTransferParameters.self), Self(HLGTransferParameters.self), Self(TransferParameters.self), Self(LogTransferParameters.self), Self(GamutCompressionParameters.self),
        Self(PrimaryColorParameters.self), Self(HueRangeParameters.self), Self(HueWeightParameters.self), Self(ColorWheelParameters.self), Self(SigmoidToneCurveParameters.self),
        Self(SegmentedToneCurveParameters.self), Self(DragoToneCurveParameters.self), Self(ToneCurveParameters.self), Self(ExtendedReinhardToneCurveParameters.self),
        Self(HableToneCurveParameters.self), Self(EETFParameters.self), Self(FilmParameters.self)
    ]

    let name: String

    var usage: Shader.UsageType { .colorEffect }

    init<Record: GradeRecord>(_: Record.Type) { name = "grade_\(Record.function)" }
}

extension ColorGradeEffect {
    public struct Grade: DrawnEffect {
        private let function: GradeFunction
        private let record: Data

        public init<Record: GradeRecord & BitwiseCopyable>(_ record: Record, in space: CDLColorSpace = .linear) {
            let bytes = Data(elements: [record]) + Data(elements: [space])
            let alignment = MemoryLayout<Record>.alignment
            function = GradeFunction(Record.self)
            self.record = bytes + Data(count: (alignment - bytes.count % alignment) % alignment)
        }

        public func draw(in _: CGSize, context _: EffectContext, budget _: EffectBudget) -> EffectDraw { EffectDraw(function, bytes: record) }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension SurfaceEffect where Self == ColorGradeEffect.Grade {
    public static func exposure(stops: Double) -> Self { Self(AffineColorParameters(simd_float3x3(diagonal: SIMD3(repeating: Float(exp2(stops)))))) }

    public static func channelMixer(
        red: SIMD3<Float> = SIMD3(1, 0, 0), green: SIMD3<Float> = SIMD3(0, 1, 0), blue: SIMD3<Float> = SIMD3(0, 0, 1), offset: SIMD3<Float> = .zero, preserveLuminance: Bool = false
    ) -> Self {
        let weights = Gamut.sRGB.luminanceWeights
        let correction = preserveLuminance ? weights - (red * weights.x + green * weights.y + blue * weights.z) : .zero
        let black = preserveLuminance ? offset - SIMD3(repeating: simd_dot(weights, offset)) : offset
        return Self(AffineColorParameters(simd_float3x3(red + correction, green + correction, blue + correction).transpose, offset: black))
    }

    public static func whiteBalance(neutral: PerceptualColor) -> Self {
        let primaries = [SIMD3<Double>(1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, 0, 1)]
        let columns = primaries.map { primary in SIMD3<Float>(PerceptualColor(gamut: .sRGB, linear: primary).adapted(from: neutral).linear(.sRGB)) }
        return Self(AffineColorParameters(simd_float3x3(columns)))
    }

    public static func cdl(
        slope: SIMD3<Float> = .one, offset: SIMD3<Float> = .zero, power: SIMD3<Float> = .one, saturation: Float = 1, space: CDLColorSpace = .agxLog
    ) -> Self {
        let exponent = pointwiseMax(power, SIMD3(repeating: .leastNonzeroMagnitude))
        let weights = Gamut.sRGB.luminanceWeights
        let record = CDLParameters(
            forward: 1, clamps: 0, slope: .init(x: slope.x, y: slope.y, z: slope.z), offset: .init(x: offset.x, y: offset.y, z: offset.z), power: .init(x: exponent.x, y: exponent.y, z: exponent.z),
            saturation: min(max(saturation, 0), 3), luma: .init(x: weights.x, y: weights.y, z: weights.z))
        return Self(record, in: space)
    }

    public static func film(_ stock: FilmStock) -> Self { Self(stock.parameters) }
}

extension AffineColorParameters {
    fileprivate init(_ matrix: simd_float3x3, offset: SIMD3<Float> = .zero) {
        let (x, y, z) = matrix.columns
        self.init(matrix: .init(rows: (SIMD4(x, 0), SIMD4(y, 0), SIMD4(z, 0), SIMD4(offset, 1))))
    }
}

// --- [RECORDS] -------------------------------------------------------------------------

extension AffineColorParameters: GradeRecord {}
extension ColorRangeParameters: GradeRecord {}
extension CDLParameters: GradeRecord {}
extension LogParameters: GradeRecord {}
extension ExponentParameters: GradeRecord {}
extension GammaTransferParameters: GradeRecord {}
extension PQTransferParameters: GradeRecord {}
extension HLGTransferParameters: GradeRecord {}
extension TransferParameters: GradeRecord {}
extension LogTransferParameters: GradeRecord {}
extension GamutCompressionParameters: GradeRecord {}
extension PrimaryColorParameters: GradeRecord {}
extension HueRangeParameters: GradeRecord {}
extension HueWeightParameters: GradeRecord {}
extension ColorWheelParameters: GradeRecord {}
extension SigmoidToneCurveParameters: GradeRecord {}
extension SegmentedToneCurveParameters: GradeRecord {}
extension DragoToneCurveParameters: GradeRecord {}
extension ToneCurveParameters: GradeRecord {}
extension ExtendedReinhardToneCurveParameters: GradeRecord {}
extension HableToneCurveParameters: GradeRecord {}
extension EETFParameters: GradeRecord {}
extension FilmParameters: GradeRecord {}
