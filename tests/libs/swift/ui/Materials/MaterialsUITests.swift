internal import CoreGraphics
internal import CustomDump
internal import Interface
internal import Rendering
internal import Testing

@testable internal import MaterialsUI

// --- [TESTS] ---------------------------------------------------------------------------

struct MaterialsUITests {

    // --- [EDITS]

    @Test func theSamplesOfOneEditAreOneStepBack() {
        let opening = MaterialEditing.Group("tint", in: History("plain"))
        let edited = ["red", "plain", "blue"].reduce(opening) { group, sample in group.accepting(group.taking(sample)) }
        var history = edited.accepted
        expectNoDifference(history.current, "blue")
        history.undo()
        expectNoDifference([history.current, String(history.canUndo)], ["plain", "false"])
        history.redo()
        expectNoDifference(history.current, "blue")
    }

    @Test func anEditReturnedToItsStartLosesNoStepAroundIt() {
        var latest = History("plain", limit: 1)
        latest.commit("red")
        var earlier = latest
        earlier.undo()
        let returned = [latest, earlier].map { opening in
            ["blue", opening.current].reduce(MaterialEditing.Group("tint", in: opening)) { group, sample in group.accepting(group.taking(sample)) }.accepted
        }
        expectNoDifference(returned, [latest, earlier])
    }

    @Test func anotherSpellingOfEqualTextIsKeptWithoutAStep() {
        let (composed, decomposed) = ("caf\u{00E9}", "cafe\u{0301}")
        let history = MaterialEditing.Group("source", in: History(composed)).taking(decomposed)
        expectNoDifference(Array(history.current.utf8), Array(decomposed.utf8))
        #expect(!history.canUndo)
    }

    // --- [RESPONSE]

    @Test(arguments: [0..<1, 1..<2]) func knotsAtOnePlaceKeepTheOrderTheyWereStatedIn(lanes: Range<Int>) {
        let knots: [(at: Float, value: Float)] = [(1, 4), (0.5, 2), (0, 1), (0.5, 3)]
        let response = MaterialResponse.Draft(FieldResponse(knots: knots.map { at, value in FieldResponse.Knot(at, value) }), over: lanes).response
        expectNoDifference(response.knots.map(\.at), [0, 0.5, 0.5, 1])
        expectNoDifference(response.knots.map(\.value.x), [1, 2, 3, 4])
    }

    @Test(arguments: [(1, true), (.nan, false), (.infinity, false)] as [(Float, Bool)]) func aDraftHoldsOnlyNumbersAResponseCanStore(value: Float, isFinite: Bool) {
        #expect(MaterialResponse.Draft(FieldResponse(knots: [FieldResponse.Knot(0, value)]), over: 0..<1).isFinite == isFinite)
    }

    // --- [PREVIEW]

    @MainActor
    @Test(
        arguments: [
            (CGSize(width: 1_001, height: 500), 3, 8_192, SIMD2(999, 500)), (CGSize(width: 1_001, height: 2_000), 3, 998, SIMD2(996, 998)), (CGSize(width: 2, height: 500), 3, 8_192, nil),
            (CGSize(width: 100, height: 0.5), 1, 8_192, nil), (CGSize(width: 100, height: 100), 0, 8_192, nil), (CGSize(width: CGFloat.infinity, height: 100), 1, 8_192, nil)
        ] as [(CGSize, Int, Int, SIMD2<Int>?)]) func aContactSheetGivesEachViewTheSameWholePixels(size: CGSize, views: Int, limit: Int, pixels: SIMD2<Int>?)
    { expectNoDifference(MaterialPreview.fitted(size, of: views, within: limit), pixels) }
}
