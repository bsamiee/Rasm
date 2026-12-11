internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Search
internal import Testing
internal import WindowLayout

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
    func preservesInitialFrameAcrossDisplayRetargetingAndUndoRedo() {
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
    }

    @Test
    func evictsOverlappingStashAndRetainsPersistedCommand() {
        let displayA = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let command = WindowCommand.stash(edge: .minX)
        let stash = StashLedger<Int>()
            .stashing(1, edge: .minX, restoredFrame: CGRect(x: 0, y: 0, width: 400, height: 400), on: displayA, peekSize: 24)
            .stashing(2, edge: .minX, restoredFrame: CGRect(x: 0, y: 100, width: 400, height: 400), on: displayA, peekSize: 24, lastCommand: command)
        expectNoDifference(Set(stash.entries.keys), [2])
        expectNoDifference(stash.stashedFrame(for: 2, in: displayA.bounds), CGRect(x: -376, y: 100, width: 400, height: 400))
        expectNoDifference(stash.persistedCommand(for: 2), command)
        expectNoDifference(stash.clearingPersistedCommand(for: 2).persistedCommand(for: 2), nil)
    }

    @Test
    func historyDiscardsOldestUndoWhenPolicyCapacityIsReached() {
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let a = CGRect(x: 10, y: 20, width: 300, height: 400)
        let b = CGRect(x: 100, y: 20, width: 300, height: 400)
        let c = CGRect(x: 200, y: 20, width: 300, height: 400)
        let d = CGRect(x: 300, y: 20, width: 300, height: 400)
        let ledger = WindowLedger<Int>(policy: LedgerPolicy(maxUndoDepth: 2))
            .recording(b, previousFrame: a, for: 7, in: display)
            .recording(c, previousFrame: b, for: 7, in: display)
            .recording(d, previousFrame: c, for: 7, in: display)
        let first = ledger.undo(for: 7)
        let second = first.ledger.undo(for: 7)
        expectNoDifference(first.frame, c)
        expectNoDifference(second.frame, b)
        expectNoDifference(second.ledger.undo(for: 7).frame, nil)
        expectNoDifference(second.ledger.initialFrame(for: 7, mappedTo: display), a)
    }

    @Test(arguments: [LayoutEdge.minX, .maxX])
    func verticalStashesRequireActualEdgeGap(_ edge: LayoutEdge) {
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let existing = CGRect(x: 0, y: 30, width: 200, height: 300)
        let stash = StashLedger<Int>().stashing(1, edge: edge, restoredFrame: existing, on: display)
        let tooClose = stash.stashingWithEvictions(
            2,
            edge: edge,
            restoredFrame: CGRect(x: 0, y: 429, width: 200, height: 100),
            on: display,
        )
        let enough = stash.stashingWithEvictions(
            2,
            edge: edge,
            restoredFrame: CGRect(x: 0, y: 430, width: 200, height: 100),
            on: display,
        )
        expectNoDifference(tooClose.evicted[1]?.restoredFrame, existing)
        expectNoDifference(Set(tooClose.ledger.entries.keys), [2])
        #expect(enough.evicted.isEmpty)
        expectNoDifference(Set(enough.ledger.entries.keys), [1, 2])
    }

    @Test(arguments: [LayoutEdge.minY, .maxY])
    func horizontalStashesRequireActualEdgeGap(_ edge: LayoutEdge) {
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let existing = CGRect(x: 50, y: 0, width: 200, height: 200)
        let stash = StashLedger<Int>().stashing(1, edge: edge, restoredFrame: existing, on: display)
        let tooClose = stash.stashingWithEvictions(
            2,
            edge: edge,
            restoredFrame: CGRect(x: 349, y: 0, width: 300, height: 100),
            on: display,
        )
        let enough = stash.stashingWithEvictions(
            2,
            edge: edge,
            restoredFrame: CGRect(x: 350, y: 0, width: 300, height: 100),
            on: display,
        )
        expectNoDifference(tooClose.evicted[1]?.restoredFrame, existing)
        expectNoDifference(Set(tooClose.ledger.entries.keys), [2])
        #expect(enough.evicted.isEmpty)
        expectNoDifference(Set(enough.ledger.entries.keys), [1, 2])
    }

    @Test
    func zeroCoexistenceGapAllowsTouchingEdgesButRejectsOverlap() {
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let policy = StashPolicy(coexistenceGap: 0)
        let existing = CGRect(x: 0, y: 50, width: 200, height: 250)
        let stash = StashLedger<Int>().stashing(1, edge: .minX, restoredFrame: existing, on: display, policy: policy)
        let overlapping = stash.stashingWithEvictions(
            2,
            edge: .minX,
            restoredFrame: CGRect(x: 0, y: 299, width: 150, height: 200),
            on: display,
            policy: policy,
        )
        let touching = stash.stashingWithEvictions(
            2,
            edge: .minX,
            restoredFrame: CGRect(x: 0, y: 300, width: 150, height: 200),
            on: display,
            policy: policy,
        )
        expectNoDifference(overlapping.evicted[1]?.restoredFrame, existing)
        expectNoDifference(Set(overlapping.ledger.entries.keys), [2])
        #expect(touching.evicted.isEmpty)
        expectNoDifference(Set(touching.ledger.entries.keys), [1, 2])
    }

    @Test
    func restashingDoesNotEvictSameWindowOrStashesOnOtherDisplaysAndEdges() {
        let a = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let b = DisplayFrame(id: 2, bounds: CGRect(x: 1000, y: 0, width: 1000, height: 800))
        let frame = CGRect(x: 0, y: 0, width: 400, height: 300)
        let stash = StashLedger<Int>()
            .stashing(1, edge: .minX, restoredFrame: frame, on: a)
            .stashing(2, edge: .maxX, restoredFrame: frame, on: a)
            .stashing(3, edge: .minX, restoredFrame: frame, on: b)
        let result = stash.stashingWithEvictions(1, edge: .minX, restoredFrame: frame, on: a)
        #expect(result.evicted.isEmpty)
        expectNoDifference(Set(result.ledger.entries.keys), [1, 2, 3])
    }

    @Test
    func stashClampsPerpendicularOriginAfterDisplayShrinksAndUsesPolicyPeek() {
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 1000))
        let resized = CGRect(x: 100, y: 50, width: 500, height: 400)
        let policy = StashPolicy(peekWidth: 30)
        let vertical = StashLedger<Int>().stashing(
            1,
            edge: .minX,
            restoredFrame: CGRect(x: 0, y: 500, width: 200, height: 150),
            on: display,
            policy: policy,
        )
        let horizontal = StashLedger<Int>().stashing(
            2,
            edge: .maxY,
            restoredFrame: CGRect(x: 0, y: 500, width: 200, height: 150),
            on: display,
            policy: policy,
        )
        expectNoDifference(vertical.stashedFrame(for: 1, in: resized, policy: policy), CGRect(x: -70, y: 300, width: 200, height: 150))
        expectNoDifference(horizontal.stashedFrame(for: 2, in: resized, policy: policy), CGRect(x: 100, y: 420, width: 200, height: 150))
        let afterResize = vertical.stashingWithEvictions(
            3,
            edge: .minX,
            restoredFrame: CGRect(x: 100, y: 140, width: 200, height: 150),
            on: DisplayFrame(id: display.id, bounds: resized),
            policy: policy,
        )
        expectNoDifference(Set(afterResize.evicted.keys), [1])
        expectNoDifference(Set(afterResize.ledger.entries.keys), [3])
    }

    @Test
    func stashPeekCannotExceedWindowExtent() {
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let stash = StashLedger<Int>().stashing(
            1,
            edge: .minX,
            restoredFrame: CGRect(x: 100, y: 100, width: 12, height: 50),
            on: display,
        )
        expectNoDifference(stash.stashedFrame(for: 1, in: display.bounds), CGRect(x: 0, y: 100, width: 12, height: 50))
    }

    @Test
    func hoveringRevealsAndLeavingHysteresisHidesStashedWindow() {
        let display = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let policy = StashPolicy(revealHysteresis: 10)
        let stash = StashLedger<Int>().stashing(
            1,
            edge: .maxX,
            restoredFrame: CGRect(x: 100, y: 100, width: 100, height: 200),
            on: display,
            policy: policy,
        )
        let revealed = stash.updatingReveal(for: 1, cursor: CGPoint(x: 980, y: 200), in: display.bounds, policy: policy)
        let held = revealed.updatingReveal(for: 1, cursor: CGPoint(x: 891, y: 200), in: display.bounds, policy: policy)
        let hidden = held.updatingReveal(for: 1, cursor: CGPoint(x: 889, y: 200), in: display.bounds, policy: policy)
        expectNoDifference(revealed.stashedFrame(for: 1, in: display.bounds, policy: policy), CGRect(x: 900, y: 100, width: 100, height: 200))
        expectNoDifference(held, revealed)
        expectNoDifference(hidden, stash)
    }

    @Test
    func explicitRevealAndReanchoringPreserveRestoredGeometryAndCommand() {
        let a = DisplayFrame(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
        let b = DisplayFrame(id: 2, bounds: CGRect(x: 1000, y: 0, width: 800, height: 600))
        let restored = CGRect(x: 1100, y: 80, width: 300, height: 250)
        let command = WindowCommand.stash(edge: .maxX)
        let hidden = StashLedger<Int>().stashing(1, edge: .maxX, restoredFrame: CGRect(x: 50, y: 50, width: 300, height: 250), on: a, lastCommand: command)
        let revealed = hidden.settingRevealed(true, for: 1).reanchoring(1, to: b, frame: restored)
        expectNoDifference(revealed.entries[1]?.displayID, b.id)
        expectNoDifference(revealed.stashedFrame(for: 1, in: b.bounds), CGRect(x: 1500, y: 80, width: 300, height: 250))
        let rehidden = revealed.settingRevealed(false, for: 1)
        expectNoDifference(rehidden.stashedFrame(for: 1, in: b.bounds), CGRect(x: 1776, y: 80, width: 300, height: 250))
        expectNoDifference(rehidden.unstashing(1).restoredFrame, restored)
        expectNoDifference(rehidden.persistedCommand(for: 1), command)
        expectNoDifference(rehidden.settingRevealed(true, for: 9), rehidden)
    }

    @Test
    func cycleContinuesLongerChordProgressButRestartsAfterDifferentOrigin() {
        let key = CycleKey(windowID: 1, cycleID: "longer")
        let prefix = CycleKey(windowID: 1, cycleID: "prefix")
        let unrelated = CycleKey(windowID: 1, cycleID: "unrelated")
        let actions = ["left", "right", "center"]
        let first = CycleProgressStore<Int, String, String>().stepping(key: key, actionIDs: actions, sequenceOriginActionID: "session-A")
        let intermediate = first.store.stepping(key: prefix, actionIDs: ["top", "bottom"], sequenceOriginActionID: "session-A")
        let second = intermediate.store.stepping(key: key, actionIDs: actions, sequenceOriginActionID: "session-A")
        let interrupted = second.store.stepping(key: unrelated, actionIDs: ["fill"], sequenceOriginActionID: "session-B")
        let restarted = interrupted.store.stepping(key: key, actionIDs: actions, sequenceOriginActionID: "session-A")
        let nextOrigin = restarted.store.stepping(key: key, actionIDs: actions, sequenceOriginActionID: "session-C")
        expectNoDifference(first.actionID, "left")
        expectNoDifference(second.actionID, "right")
        expectNoDifference(restarted.actionID, "left")
        expectNoDifference(nextOrigin.actionID, "left")
        expectNoDifference(nextOrigin.store.cursors[key]?.sequenceOriginActionID, "session-C")
    }

    @Test
    func screenChangeDoesNotAdvanceCycleOrDiscardDuplicateOccurrence() {
        let key = CycleKey(windowID: 3, cycleID: "sequence")
        let actions = ["a", "b", "a", "c"]
        let selected = CycleProgressStore<Int, String, String>(
            cursors: [key: CycleCursor(childActionID: "a", lastKnownIndex: 2, sequenceOriginActionID: "origin")]
        )
        let screenChange = selected.stepping(key: key, actionIDs: actions, triggeredFromScreenChange: true)
        expectNoDifference(screenChange.selectedIndex, 2)
        expectNoDifference(screenChange.store, selected)
        let resumed = screenChange.store.stepping(key: key, actionIDs: actions)
        expectNoDifference(resumed.actionID, "c")
    }

    @Test
    func workspaceSnapshotRoundTripsMultipleZonesAndDecodesSingleZone() throws {
        let uuid = try #require(UUID(uuidString: "3406A9C4-56CF-4F47-A62B-40BADC8DF7D9"))
        let snapshot = WorkspaceAppSnapshot(
            bundleID: "example.editor",
            displayUUID: uuid,
            normalizedFrame: CGRect(x: 0, y: 0, width: 0.8, height: 0.5),
            zoneIndices: [0, 2, 3],
        )
        let encoded = try JSONEncoder().encode(snapshot)
        let decoded = try JSONDecoder().decode(WorkspaceAppSnapshot.self, from: encoded)
        expectNoDifference(decoded, snapshot)
        expectNoDifference(decoded.zoneIndices, [0, 2, 3])
        let legacy = Data(
            """
            {"bundleID":"example.editor","displayUUID":"3406A9C4-56CF-4F47-A62B-40BADC8DF7D9","normalizedFrame":[[0,0],[0.8,0.5]],"zoneIndex":4}
            """.utf8
        )
        let single = try JSONDecoder().decode(WorkspaceAppSnapshot.self, from: legacy)
        expectNoDifference(single.zoneIndices, [4])
        expectNoDifference(single.zoneIndex, 4)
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
