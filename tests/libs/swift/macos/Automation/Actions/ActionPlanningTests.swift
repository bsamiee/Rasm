internal import AccessibilityControl
internal import AppKit
internal import CustomDump
internal import Search
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct ActionPlanningTests {
    @Test func competingPressesDiscloseOnlyAvailableUnprotectedLabels() {
        let visible = element(1, .button, [.title: .text(value: "Save")])
        let hidden = element(2, .textField, [.title: .text(value: "Private"), .containsProtectedContent: .bool(value: true)])
        let names = ["AXButton \"Save\"", "AXTextField", NSAccessibility.Role.unknown.rawValue]
        expectNoDifference(ActionStep.ambiguousPress([.success(visible), .success(hidden), .failure(.unanswered)]), .unmatched(SearchError(subject: "item", reason: .ambiguous, candidates: names)))
    }

    @Test func failedSupportAndDescriptionReadsRemainFailures() {
        let support = ElementMetadata(actions: .failure(.unanswered))
        let label = ElementMetadata(actions: .success([.press, .showMenu]), descriptions: [.showMenu: .failure(.unanswered)])
        #expect(throws: AutomationError.unanswered) { try ActionStep.action(named: .press, in: support) }
        #expect(throws: AutomationError.unanswered) { try ActionStep.action(named: .press, in: label) }
    }

    @Test(arguments: [NSAccessibility.Action.raise, .showMenu]) func anActionCanBeNamedByItsDescription(action: NSAccessibility.Action) throws(any Error) {
        let requested = NSAccessibility.Action(rawValue: "Open")
        let offered = ElementMetadata(actions: .success([requested, action, action]), descriptions: [action: .success("Open")])
        expectNoDifference(try ActionStep.action(named: requested, in: offered), action)
    }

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
