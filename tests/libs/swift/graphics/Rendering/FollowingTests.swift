internal import CustomDump
internal import Foundation
internal import Rendering
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct FollowingTests {
    private func read(knots: String) throws -> Following { try JSONDecoder().decode(Following.self, from: Data(#"{"field": {"field_value": {"value": 1}}, "knots": \#(knots)}"#.utf8)) }

    @Test(
        arguments: [
            ("4", "knots"), ("[[0]]", "knots[0]"), ("[[0, 1], [[0, 3], 1]]", "knots[1][0]"), (#"[["left", 1]]"#, "knots[0][0]"), ("[[0, [1, null]]]", "knots[0][1][1]"),
            ("[[0, [1, 2, 3, 4, 5]]]", "knots[0][1]")
        ]) func aKnotThatStatesNoAnswerIsRefusedWhereItLies(knots: String, place: String)
    {
        let refused = #expect(throws: RenderingError.self) { try read(knots: knots) }
        expectNoDifference(refused?.refusal?.place, place)
        expectNoDifference(refused?.refusal?.reason, .malformed)
    }
}
