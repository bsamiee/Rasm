internal import Search
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct ActionPlanningTests {
    @Test(arguments: [(1, "Blue", 2), (3, "Red", -2), (2, "Green", 0)]) func movesOnlyAcrossKnownItems(start: Int, target: String, distance: Int) throws {
        let movement = try ActionStep.menuMovement(in: [nil, "Red", "Green", "Blue"], from: start, to: target)
        #expect(movement == distance)
    }

    @Test(arguments: [nil, -1, 0, 1, 3] as [Int?]) func anUnknownOriginOrAnUnlabelledItemBlocksMovement(start: Int?) {
        #expect(throws: AutomationError.refused) { try ActionStep.menuMovement(in: ["Red", nil, "Blue"], from: start, to: "Blue") }
    }

    @Test(arguments: [("Red", .ambiguous, ["Red", "Red"]), ("Green", .missing, ["Red", "Blue", "Red"])] as [(String, SearchError.Reason, [String])]) func reportsAmbiguityAndMissingItemsSeparately(
        target: String, reason: SearchError.Reason, candidates: [String]
    ) {
        let failure = SearchError(subject: "item", reason: reason, query: target, candidates: candidates)
        #expect(throws: AutomationError.unmatched(failure)) { try ActionStep.menuMovement(in: ["Red", nil, "Blue", "Red"], from: 2, to: target) }
    }
}
