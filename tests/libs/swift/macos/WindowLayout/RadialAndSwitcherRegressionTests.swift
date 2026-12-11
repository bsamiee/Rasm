internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing
internal import WindowLayout

// --- [OPERATIONS] ----------------------------------------------------------------------

@Suite
struct RadialAndSwitcherRegressionTests {
    @Test
    func clampedRadialOriginTracksDisplacementFromPhysicalTriggerAndContinuesAtEdge() {
        let origin = CGPoint(x: 110, y: 110)
        let initial = RadialState(origin: origin, slotCount: 8, pointer: CGPoint(x: 10, y: 10))
        let small = RadialGeometry.step(initial, pointer: CGPoint(x: 20, y: 10))
        expectNoDifference(small.outcome, .center)
        expectNoDifference(small.state.virtualPointer, CGPoint(x: 120, y: 110))

        let edgeMovement = RadialGeometry.step(small.state, pointer: CGPoint(x: 20, y: 10), movement: CGVector(dx: 60, dy: 0))
        expectNoDifference(edgeMovement.outcome, .slot(index: 2, ring: 0))
        expectNoDifference(edgeMovement.state.virtualPointer, CGPoint(x: 180, y: 110))
        expectNoDifference(edgeMovement.state.accumulatedDelta, CGVector(dx: 70, dy: 0))
    }

    @Test
    func radialOddSlotReversalsUseAnglesRatherThanSlotIndexDistance() {
        let start = RadialState(origin: .zero, slotCount: 5)
        let outer = RadialGeometry.step(start, pointer: CGPoint(x: 0, y: -120))

        let inward = RadialGeometry.step(outer.state, pointer: CGPoint(x: 40, y: 30))
        expectNoDifference(inward.outcome, .resumeCurrent)
        expectNoDifference(inward.state.currentSlot, 0)
        expectNoDifference(inward.state.ringIndex, 1)

        let throughOrigin = RadialGeometry.step(outer.state, pointer: CGPoint(x: -1, y: 50))
        expectNoDifference(throughOrigin.outcome, .slot(index: 3, ring: 0))
    }

    @Test
    func radialCommitAndCancelThresholdsAreIndependent() {
        let metrics = RadialMetrics(commitRadius: 40, cancelRadius: 10)
        let start = RadialState(origin: .zero)
        let center = RadialGeometry.step(start, pointer: CGPoint(x: 25, y: 0), metrics: metrics)
        expectNoDifference(center.outcome, .center)
        let committed = RadialGeometry.step(center.state, pointer: CGPoint(x: 45, y: 0), metrics: metrics)
        expectNoDifference(committed.outcome, .slot(index: 2, ring: 0))
        let retained = RadialGeometry.step(committed.state, pointer: CGPoint(x: 25, y: 0), metrics: metrics)
        expectNoDifference(retained.outcome, .resumeCurrent)
        let cancelled = RadialGeometry.step(retained.state, pointer: CGPoint(x: 5, y: 0), metrics: metrics)
        expectNoDifference(cancelled.outcome, .cancelled)
        expectNoDifference(RadialGeometry.step(cancelled.state, pointer: .zero, metrics: metrics).outcome, .cancelled)
    }

    @Test
    func oppositeCommandsReflectRegionsAndReverseDirectionalCommands() {
        let topLeft = WindowCommand.place(action: .region(rect: CGRect(x: 0, y: 0, width: 0.5, height: 0.25)))
        expectNoDifference(topLeft.opposite, .place(action: .region(rect: CGRect(x: 0.5, y: 0.75, width: 0.5, height: 0.25))))
        expectNoDifference(WindowPlacement.PlacementPreset.leftThird.command.opposite, WindowPlacement.PlacementPreset.rightThird.command)
        expectNoDifference(WindowPlacement.PlacementPreset.rightThird.command.opposite, WindowPlacement.PlacementPreset.leftThird.command)
        expectNoDifference(WindowCommand.tileFocus(direction: .up).opposite, .tileFocus(direction: .down))
        expectNoDifference(WindowCommand.stripMove(offset: 3).opposite, .stripMove(offset: -3))
        expectNoDifference(WindowCommand.place(action: .doubleAxis(axis: .horizontal)).opposite, .place(action: .halveAxis(axis: .horizontal)))
        expectNoDifference(WindowCommand.system(command: .close).opposite, nil)
    }

    @Test
    func targetRequirementUsesSelectedPairBranchAndWindowScopedCycleProgress() {
        let paired = WindowCommand.paired(primary: .space(selector: .next), opposite: .undo)
        #expect(!paired.requiresTargetWindow)
        #expect(paired.requiresTargetWindow(shiftHeld: true))
        let command = WindowCommand.cycle(id: "global-effects", steps: [.stripCenter, .space(selector: .next)], reverseOnShift: true)
        #expect(command.requiresTargetWindow)
        #expect(WindowCommand.paired(primary: command, opposite: .stripCenter).requiresTargetWindow)
        #expect(!WindowCommand.paired(primary: command, opposite: .stripCenter).requiresTargetWindow(shiftHeld: true))
    }

    @Test
    func ruleCompilationKeepsMissingPatternsDistinctFromInvalidPatternsAndRoundTrips() throws {
        let valid = WindowRule(outcome: WindowRuleOutcome(zoneIndex: 1), titlePattern: "^Report \\d+$", rolePattern: "^AXWindow$")
        let invalid = WindowRule(outcome: WindowRuleOutcome(zoneIndex: 2), titlePattern: "[")
        let unconstrained = WindowRule(outcome: WindowRuleOutcome(zoneIndex: 3))
        let matcher = RuleMatcher(rules: [valid, invalid, unconstrained], excludedApps: ["ignore"])
        let roundTrip = try JSONDecoder().decode(RuleMatcher.self, from: JSONEncoder().encode(matcher))
        expectNoDifference(roundTrip, matcher)
        #expect(valid.hasValidPatterns)
        #expect(!invalid.hasValidPatterns)
        expectNoDifference(roundTrip.matchingOutcomes(for: RuleTarget(appBundleID: "app", title: "Report 82", role: "AXWindow")).compactMap(\.zoneIndex), [1, 3])
        expectNoDifference(roundTrip.matchingOutcomes(for: RuleTarget(appBundleID: "app", title: "Report 82")).compactMap(\.zoneIndex), [3])
        #expect(roundTrip.matchingOutcomes(for: RuleTarget(appBundleID: "ignore", title: "Report 82", role: "AXWindow")).isEmpty)
    }

    @Test
    func legacyRuleAndRadialMetricsJSONRetainTheirFieldContracts() throws {
        let ruleJSON = """
            {"id":"CAFECAFE-0000-4000-8000-000000000001","titlePattern":"^Document$","outcome":{"zoneIndex":7,"isOneShot":false}}
            """
        let rule = try JSONDecoder().decode(WindowRule.self, from: Data(ruleJSON.utf8))
        expectNoDifference(rule.titlePattern, "^Document$")
        expectNoDifference(rule.appBundlePattern, nil)
        #expect(RuleMatcher().matches(rule, target: RuleTarget(appBundleID: "app", title: "Document")))
        let encodedRule = try String(decoding: JSONEncoder().encode(rule), as: UTF8.self)
        #expect(encodedRule.contains("\"titlePattern\":\"^Document$\""))
        #expect(!encodedRule.contains("titleExpression"))

        let metricsJSON = """
            {"outerRadius":110,"innerRadius":34,"deadzoneRadius":18,"cardinalBiasDegrees":6,"swipeStepThreshold":40,"magnifyStepThreshold":0.15,"antiSpinCutoffDegrees":179,"ringStepWidth":44}
            """
        let metrics = try JSONDecoder().decode(RadialMetrics.self, from: Data(metricsJSON.utf8))
        expectNoDifference(metrics.commitRadius, 34)
        expectNoDifference(metrics.cancelRadius, 18)
        expectNoDifference(metrics.originCrossingDegrees, 150)
        expectNoDifference(metrics, .standard)
    }

    @Test
    func tabGroupIdentityCannotCollideWithStandaloneWindowIDsOrOtherApps() {
        let candidates = [
            SwitcherCandidate(id: "1", appBundleID: "a", appName: "A", title: "Tab", tabGroupID: "3", mruRank: 3),
            SwitcherCandidate(id: "2", appBundleID: "a", appName: "A", title: "Recent Tab", tabGroupID: "3", mruRank: 1),
            SwitcherCandidate(id: "3", appBundleID: "a", appName: "A", title: "Standalone", mruRank: 2),
            SwitcherCandidate(id: "4", appBundleID: "b", appName: "B", title: "Other App Tab", tabGroupID: "3", mruRank: 4),
        ]
        let state = SwitcherState.resolve(profile: SwitcherProfile(slot: 1, title: "Tabs", filter: SwitcherFilter(groupTabs: true)), candidates: candidates, selectedID: "1")
        expectNoDifference(state.items.map(\.id), ["2", "3", "4"])
        expectNoDifference(state.groupCounts, ["2": 2, "3": 1, "4": 1])
        expectNoDifference(state.selectedCandidate?.id, "2")
    }

    @Test
    func groupedSwitcherSearchFindsMatchingNonrepresentativeWindowAfterFiltering() {
        let candidates = [
            SwitcherCandidate(id: 1, appBundleID: "a", appName: "A", title: "Notes", mruRank: 1),
            SwitcherCandidate(id: 2, appBundleID: "a", appName: "A", title: "Budget", mruRank: 2),
            SwitcherCandidate(id: 3, appBundleID: "a", appName: "A", title: "Budget Hidden", mruRank: 0, isHidden: true),
            SwitcherCandidate(id: 4, appBundleID: "b", appName: "B", title: "Budget", mruRank: 0),
        ]
        let filter = SwitcherFilter(activeAppOnly: true, includeHidden: false, groupByApp: true)
        let state = SwitcherState.resolve(profile: SwitcherProfile(slot: 2, title: "Apps", filter: filter), candidates: candidates, activeAppBundleID: "a", query: "Budget")
        expectNoDifference(state.items.map(\.id), [2])
        expectNoDifference(state.groupCounts, [2: 2])
        expectNoDifference(state.navigating(.next).groupCounts, [2: 2])
    }
}
