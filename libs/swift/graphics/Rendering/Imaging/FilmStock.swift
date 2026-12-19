public import Color
internal import Foundation
public import ImagingLayout
internal import ShadingLayout
public import simd

// --- [MODELS] --------------------------------------------------------------------------

public struct FilmCharacteristic: Sendable {
    public let parameters: FilmDensityParameters

    public init(logExposure: ClosedRange<Float>, toe: SIMD2<Float>, shoulder: SIMD2<Float>, density: Float) throws(RenderingError) {
        let floor = logExposure.lowerBound
        let latitude = logExposure.upperBound - floor
        let fog = exp2(floor)
        try RenderingError.require(
            latitude.isNormal && latitude > 0 && fog.isNormal && density.isFinite && density >= 0 && toe.x >= 0 && toe.x < shoulder.x && shoulder.x < 1 && toe.y >= 0 && toe.y < shoulder.y
                && shoulder.y < 1 && (toe.x > 0 || toe.y == 0), .parameters)
        let inverseLatitude = 1 / latitude
        let slope = (shoulder.y - toe.y) / (shoulder.x - toe.x)
        let toePower = toe.y > 0 ? slope * toe.x / toe.y : 1
        let shoulderPower = slope * (1 - shoulder.x) / (1 - shoulder.y)
        try RenderingError.require([inverseLatitude, slope, toePower, shoulderPower].allSatisfy { $0.isFinite && $0 > 0 }, .parameters)
        parameters = FilmDensityParameters(
            fog: fog, logFloor: floor, inverseLatitude: inverseLatitude, toe: .init(x: toe.x, y: toe.y), shoulder: .init(x: shoulder.x, y: shoulder.y), toePower: toePower,
            shoulderPower: shoulderPower, slope: slope, density: density)
    }

    public func transmission(for light: Float) -> Float {
        let film = parameters
        let exposure = min(max(0, (log2(max(light, 0) + film.fog) - film.logFloor) * film.inverseLatitude), 1)
        let response: Float =
            switch exposure {
            case ..<film.toe.x: film.toe.y * pow(exposure / film.toe.x, film.toePower)
            case ..<film.shoulder.x: film.toe.y.addingProduct(film.slope, exposure - film.toe.x)
            default: 1 - (1 - film.shoulder.y) * pow((1 - exposure) / (1 - film.shoulder.x), film.shoulderPower)
            }
        return exp2(-film.density * response)
    }
}

public struct FilmStock: Equatable, Sendable {
    public let parameters: FilmParameters

    public init(
        negative: FilmCharacteristic, print: FilmCharacteristic, exposureStops: Float, printStops: Float, primaries: simd_float3x3 = matrix_identity_float3x3, preFilter: SIMD3<Float> = .one,
        backlight: SIMD3<Float> = .one, postFilter: SIMD3<Float> = .one, luminance: SIMD3<Float> = PerceptualColor.rec709LuminanceWeightsFloat, blackPoint: Float? = nil, midtoneSaturation: Float = 1,
        midtoneWindow: ClosedRange<Float> = 0...1
    ) throws(RenderingError) {
        let energy = exp2(exposureStops)
        let enlarger = exp2(printStops)
        let negativeWhite = exp2(-negative.parameters.density)
        let weight = simd_reduce_add(luminance)
        let determinant = simd_determinant(primaries)
        let width = midtoneWindow.upperBound - midtoneWindow.lowerBound
        let scalars = [energy, enlarger, negativeWhite, weight, determinant, midtoneSaturation, width, midtoneWindow.lowerBound]
        try RenderingError.require(
            scalars.allSatisfy(\.isFinite) && energy > 0 && enlarger > 0 && negativeWhite > 0 && weight > 0 && determinant != 0 && midtoneSaturation >= 0
                && [preFilter, backlight, postFilter, luminance].allSatisfy { vector in (0..<3).allSatisfy { (0...Float.greatestFiniteMagnitude).contains(vector[$0]) } }, .parameters)
        let exposed = primaries * simd_float3x3(diagonal: preFilter * energy)
        let returned = simd_float3x3(diagonal: postFilter) * primaries.inverse
        let lamp = primaries * backlight * enlarger
        let weights = luminance / weight
        let paper = lamp * negativeWhite
        let printWhite = SIMD3(print.transmission(for: paper.x), print.transmission(for: paper.y), print.transmission(for: paper.z))
        let printScale = SIMD3<Float>.one / printWhite
        let black = blackPoint ?? simd_dot(SIMD3(print.transmission(for: lamp.x), print.transmission(for: lamp.y), print.transmission(for: lamp.z)) * printScale, weights)
        let vectors = [lamp, printScale, exposed.columns.0, exposed.columns.1, exposed.columns.2, returned.columns.0, returned.columns.1, returned.columns.2]
        try RenderingError.require(black.isFinite && (0..<3).allSatisfy { lamp[$0] > 0 } && vectors.allSatisfy { vector in (0..<3).allSatisfy { vector[$0].isFinite } }, .parameters)
        parameters = FilmParameters(
            negative: negative.parameters, print: print.parameters, backlight: .init(x: lamp.x, y: lamp.y, z: lamp.z), printScale: .init(x: printScale.x, y: printScale.y, z: printScale.z),
            weights: .init(x: weights.x, y: weights.y, z: weights.z), blackPoint: min(black, Float(1).nextDown), midtoneSaturation: midtoneSaturation,
            midtoneWindow: .init(x: midtoneWindow.lowerBound + width / 2, y: width / 2), exposure: Self.packed(exposed), returned: Self.packed(returned))
    }

    private static func packed(_ matrix: simd_float3x3) -> PackedFloat4x4 {
        let (red, green, blue) = matrix.columns
        return .init(rows: (SIMD4(red, 0), SIMD4(green, 0), SIMD4(blue, 0), SIMD4(0, 0, 0, 1)))
    }

    public static func == (left: Self, right: Self) -> Bool { withUnsafeBytes(of: left.parameters) { lhs in withUnsafeBytes(of: right.parameters) { rhs in unsafe lhs.elementsEqual(rhs) } } }
}
