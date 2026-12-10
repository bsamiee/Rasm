import CoreGraphics
import CustomDump
import Foundation
import Search
import Testing
import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct RadialLedgerCommandTests {
    @Test
    func tracksRadialRingsWithAntiSpinGuardAndClampsOriginInsideBounds() {
        let bounds = CGRect(x: 0, y: 0, width: 1000, height: 800)
        let clamped = RadialGeometry.clampedOrigin(CGPoint(x: 10, y: 10), outerRadius: 110, in: bounds)
        expectNoDifference(clamped, CGPoint(x: 110, y: 110))

        let initial = RadialState(origin: CGPoint(x: 500, y: 400), slotCount: 8)
        let center = RadialGeometry.step(initial, pointer: CGPoint(x: 505, y: 405))
        expectNoDifference(center.outcome, .center)

        let east = RadialGeometry.step(center.state, pointer: CGPoint(x: 550, y: 400))
        expectNoDifference(east.outcome, .slot(index: 2, ring: 0))

        let ring1 = RadialGeometry.step(east.state, pointer: CGPoint(x: 590, y: 400))
        expectNoDifference(ring1.outcome, .slot(index: 2, ring: 1))

        let inward = RadialGeometry.step(ring1.state, pointer: CGPoint(x: 550, y: 400))
        expectNoDifference(inward.outcome, .resumeCurrent)
    }

    @Test
    func managesUndoStackScreenRetargetingCycleCursorAndStashConflict() {
        let displayA = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let displayB = DisplayFrame(id: 2, bounds: CGRect(x: 1000, y: 0, width: 2000, height: 1000))
        let ledger = WindowLedger<Int>()
            .recording(CGRect(x: 0, y: 0, width: 500, height: 1000), previousFrame: CGRect(x: 100, y: 100, width: 400, height: 500), for: 7, in: displayA)
        let retargeted = ledger.retargetingScreen(for: 7, to: displayB)
        expectNoDifference(retargeted.initialFrame(for: 7, mappedTo: displayB), CGRect(x: 1200, y: 100, width: 800, height: 500))

        let undone = ledger.undo(for: 7)
        expectNoDifference(undone.frame, CGRect(x: 100, y: 100, width: 400, height: 500))
        let redone = undone.ledger.redo(for: 7)
        expectNoDifference(redone.frame, CGRect(x: 0, y: 0, width: 500, height: 1000))

        let command = WindowCommand.stash(edge: .minX)
        let stash = StashLedger<Int>()
            .stashing(1, edge: .minX, restoredFrame: CGRect(x: 0, y: 0, width: 400, height: 400), on: displayA, peekSize: 24)
            .stashing(2, edge: .minX, restoredFrame: CGRect(x: 0, y: 100, width: 400, height: 400), on: displayA, peekSize: 24, lastCommand: command)
        expectNoDifference(stash.entries.count, 1)
        expectNoDifference(stash.stashedFrame(for: 2, in: displayA.bounds), CGRect(x: -376, y: 100, width: 400, height: 400))
        expectNoDifference(stash.persistedCommand(for: 2), command)
        expectNoDifference(stash.clearingPersistedCommand(for: 2).persistedCommand(for: 2), nil)
    }

    @Test
    func roundTripsTaggedWindowCommandJSONMatchesRulesAndRanksSwitcherCandidates() throws {
        let command = WindowCommand.paired(
            primary: .place(action: .region(rect: WindowPlacement.leftHalf)),
            opposite: .place(action: .region(rect: WindowPlacement.rightHalf)),
        )
        let json = try command.encodedJSON()
        let text = try #require(String(data: json, encoding: .utf8))
        #expect(text.contains("\"_tag\":\"paired\""))
        expectNoDifference(try WindowCommand.decoded(from: json), command)

        let matcher = RuleMatcher(
            rules: [WindowRule(outcome: WindowRuleOutcome(zoneIndex: 2), appBundlePattern: "^com\\.example\\.")],
            excludedApps: ["com.example.ignored"],
        )
        expectNoDifference(matcher.matchingOutcomes(for: RuleTarget(appBundleID: "com.example.editor", title: "Doc")).first?.zoneIndex, 2)
        expectNoDifference(matcher.matchingOutcomes(for: RuleTarget(appBundleID: "com.example.ignored", title: "Doc")), [])

        let candidates = [
            SwitcherCandidate(id: 1, appBundleID: "com.a", appName: "Alpha", title: "Notes", mruRank: 2),
            SwitcherCandidate(id: 2, appBundleID: "com.b", appName: "Beta", title: "WindowLayout", mruRank: 1),
        ]
        let state = SwitcherState.resolve(
            profile: SwitcherProfile(slot: 1, title: "All"),
            candidates: candidates,
            query: "layout",
        )
        expectNoDifference(state.selectedCandidate?.id, 2)

        let activeOnly = SwitcherState.resolve(
            profile: SwitcherProfile(slot: 2, title: "Active", filter: SwitcherFilter(activeAppOnly: true)),
            candidates: candidates,
            activeAppBundleID: "com.a",
        )
        expectNoDifference(activeOnly.items.map(\.id), [1])
    }
}
