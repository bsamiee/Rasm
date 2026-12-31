internal import CustomDump
internal import Foundation
internal import Imaging
internal import ImagingLayout
internal import ParametersLayout
internal import Rendering
internal import ShadingLayout
internal import Testing

// --- [FIXTURES] ------------------------------------------------------------------------

private func matrix(last: Float) -> imaging_affine {
    let lanes: (Float) -> SIMD4<Float> = { row in SIMD4(row, row + 0.25, row + 0.5, row + 0.75) }
    return imaging_affine(matrix: packed_float4x4(rows: (lanes(0), lanes(1), lanes(2), SIMD4(3, 3.25, 3.5, last))))
}

private func curve(end: Int32) -> imaging_channel_curve {
    var curve = imaging_channel_curve()
    (curve.red.start, curve.blue.end, curve.length) = (-2, end, 16)
    return curve
}

private func channels(alpha: imaging_channel_source) -> imaging_channels { imaging_channels(source: .init(), red: .source_blue, green: .input_green, blue: .input_red, alpha: alpha) }

private func hues(blue: Float) -> imaging_hue_curve { imaging_hue_curve(curves: .init(), style: .linear, luminance: packed_float3(x: 0.2, y: 0.7, z: blue)) }

private func kept<Value: Codable>(_ value: Value) throws -> Value { try JSONDecoder().decode(Value.self, from: JSONEncoder().encode(value)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct ColorStepTests {
    @Test(
        arguments: [
            (ColorStep(matrix(last: 1)), ColorStep(matrix(last: 2))), (ColorStep(curve(end: 3)), ColorStep(curve(end: 4))),
            (ColorStep(channels(alpha: .input_alpha)), ColorStep(channels(alpha: .source_alpha))), (ColorStep(hues(blue: 0.1)), ColorStep(hues(blue: 0.2)))
        ] as [(ColorStep, ColorStep)]) func aRecordWithoutParametersKeepsEachOfItsLanes(step: ColorStep, changed: ColorStep) throws
    {
        #expect(step != changed)
        expectNoDifference(try kept([step, changed]), [step, changed])
    }

    @Test func aStepThisBuildLacksIsRefusedByItsName() {
        #expect(throws: RenderingError.refused(.init(.unknown, at: "imaging_sepia", stating: "This build has no color step named imaging_sepia"))) {
            try JSONDecoder().decode(ColorStep.self, from: Data(#"{"step": "imaging_sepia"}"#.utf8))
        }
    }

    @Test(arguments: [[], [1, 3], [700, 325]]) func aTableOfUnevenRowsKeepsItsPaddingInADocument(widths: [Int]) throws {
        let table = ColorTable(widths.map { width in (0..<width).map { index in SIMD4(Float(index), 0.1, -1, 1) } })
        expectNoDifference(try kept(table), table)
    }

    @Test func aLogarithmicBlendNeedsAnEndToItsLatitude() {
        #expect(throws: RenderingError.unmet(.parameters)) { try BlendingSpace.logarithmic(latitude: .infinity).parameters(.multiply) }
    }
}
