internal import CoreGraphics
internal import CustomDump
internal import Rendering
internal import ShadingLayout
internal import Testing

@testable internal import MaterialsUI

// --- [TESTS] ---------------------------------------------------------------------------

struct MaterialsUITests {

    // --- [RESPONSE]

    @Test func aResponseForThreeLanesKeepsItsMeasureAndOnlyItsLocalValues() {
        let stated = FieldResponse(knots: [.init(0.75, SIMD4(7, 8, 9, 10)), .init(0.25, SIMD4(1, 2, 3, 4))], blend: .linear, measure: .area)
        let edited = MaterialResponse.Draft(stated, over: 1..<4).response
        let expected = FieldResponse(knots: [.init(0.25, SIMD4(1, 2, 3, 0)), .init(0.75, SIMD4(7, 8, 9, 0))], blend: .linear, measure: .area)
        expectNoDifference(edited, expected)
    }

    @Test(arguments: [0..<1, 1..<2]) func knotsAtOnePlaceKeepTheOrderTheyWereStatedIn(lanes: Range<Int>) {
        let knots: [(at: Float, value: Float)] = [(1, 4), (0.5, 2), (0, 1), (0.5, 3)]
        let response = MaterialResponse.Draft(FieldResponse(knots: knots.map { at, value in FieldResponse.Knot(at, value) }), over: lanes).response
        expectNoDifference(response.knots.map(\.at), [0, 0.5, 0.5, 1])
        expectNoDifference(response.knots.map(\.value.x), [1, 2, 3, 4])
    }

    @Test(arguments: [-1..<1, 1..<1, 1..<5]) func aDraftRejectsLanesOutsideItsVector(lanes: Range<Int>) {
        let response = FieldResponse(knots: [.init(0, 1)])
        #expect(!MaterialResponse.Draft(response, over: lanes).isFinite)
    }

    @Test(arguments: [(1, true), (.nan, false), (.infinity, false)] as [(Float, Bool)]) func aDraftHoldsOnlyNumbersAResponseCanStore(value: Float, isFinite: Bool) {
        #expect(MaterialResponse.Draft(FieldResponse(knots: [FieldResponse.Knot(0, value)]), over: 0..<1).isFinite == isFinite)
    }

    // --- [PREVIEW]

    @MainActor
    @Test(
        arguments: [
            (CGSize(width: 1_001, height: 500), 3, 8_192, SIMD2(999, 500)), (CGSize(width: 1_001, height: 2_000), 3, 998, SIMD2(996, 998)), (CGSize(width: 2, height: 500), 3, 8_192, nil),
            (CGSize(width: 100, height: 0.5), 1, 8_192, nil), (CGSize(width: 100, height: 100), 0, 8_192, nil), (CGSize(width: CGFloat.infinity, height: 100), 1, 8_192, nil),
            (CGSize(width: 12, height: 8), 4, 3, nil), (CGSize(width: 12, height: 8), 4, 4, SIMD2(4, 4)), (CGSize(width: 12, height: CGFloat.nan), 4, 4, nil)
        ] as [(CGSize, Int, Int, SIMD2<Int>?)]) func aContactSheetGivesEachViewTheSameWholePixels(size: CGSize, views: Int, limit: Int, pixels: SIMD2<Int>?)
    { expectNoDifference(MaterialPreview.fitted(size, of: views, within: limit), pixels) }
}
