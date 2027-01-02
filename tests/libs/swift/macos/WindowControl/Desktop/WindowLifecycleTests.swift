internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowLifecycleTests {

    // --- [RULES]

    @Test(arguments: [(true, [0.5]), (false, [0.5, 0.5])] as [(Bool, [Float])]) func aOneTimeRuleActsOnTheFirstWindowItMatchesAlone(isOneShot: Bool, opacities: [Float]) {
        var state = ruled(WindowRuleOutcome(opacity: 0.5, isOneShot: isOneShot))
        let effects = ([10, 11] as [WindowSnapshot.ID]).flatMap { id in state.reduce(.windowsObserved([WindowSnapshot(id, bundleID: "com.example.Term")])) }
        expectNoDifference(effects.compactMap { effect in effect[case: \.setWindowAlpha]?.alpha }, opacities)
    }

    @Test func aRuleSendsANewWindowOutOfSightToItsWorkspace() throws {
        var state = ruled(WindowRuleOutcome(workspaceSlot: 2))
        let effects = state.reduce(.windowsObserved([WindowSnapshot(12, bundleID: "com.example.Term")]))
        let hidden = try #require(effects.compactMap { effect in effect[case: \.hideWindow] }.first)
        expectNoDifference(effects.count, 1)
        expectNoDifference(hidden.window.id, 12)
        expectNoDifference(hidden.displayBounds, primaryDisplay.bounds)
        expectNoDifference(state.managed[12]?.home?.slot, 2)
    }

    @Test func theKeyOfAScratchpadShowsItWithFocusAndThenHidesIt() throws {
        var state = ruled(WindowRuleOutcome(workspaceSlot: 2, scratchpadName: "term"))
        let toggle = WindowCommand.workspace(.toggleScratchpad(name: "term"))
        let opened = state.reduce(.windowsObserved([WindowSnapshot(12, bundleID: "com.example.Term")]))
        let window = try #require(state.windows[12])
        state.managed[12]?.isHiddenByWorkspace = true
        let shown = state.run(toggle)
        state.managed[12]?.isHiddenByWorkspace = false
        let hidden = state.run(toggle)
        expectNoDifference(opened.compactMap { effect in effect[case: \.hideWindow]?.window.id }, [12])
        expectNoDifference(shown, [.restoreWindow(window: window, targetSpaceID: 10), .focusWindow(window: window, sameAppHandoff: false)])
        expectNoDifference(hidden.compactMap { effect in effect[case: \.hideWindow]?.window.id }, [12])
    }

    private func ruled(_ outcome: WindowRuleOutcome) -> DesktopState {
        var state = DesktopState([])
        state.settings.rules = RuleMatcher(rules: [WindowRule(outcome: outcome, appBundlePattern: RulePattern(rawValue: "Term$"))])
        return state
    }

    // --- [VISIBILITY]

    @Test func missionControlHidesOverlaysAndRestoresFocusBorderWhenEnded() {
        var state = DesktopState([WindowSnapshot(1)])
        state.run(.switcher(.open(slot: 1)))
        #expect(state.interactionMode.is(\.switcher))

        _ = state.reduce(.windowServer(.missionControlChanged(active: true)))
        expectNoDifference(state.interactionMode, .idle)

        _ = state.reduce(.windowServer(.missionControlChanged(active: false)))
        expectNoDifference(state.overlays, DesktopOverlays(border: state.windows[1]))
    }

    @Test func switchingTheWorkspaceExchangesItsWindowsAndLeavesStickyOnes() throws {
        var state = DesktopState([WindowSnapshot(1), WindowSnapshot(2, isSticky: true), WindowSnapshot(3)])
        let source = try #require(state.workspaceKey(for: 10, slot: 1))
        let destination = try #require(state.workspaceKey(for: 10, slot: 2))
        state.managed = [1: ManagedWindow(home: source), 2: ManagedWindow(home: source), 3: ManagedWindow(home: destination, isHiddenByWorkspace: true)]
        let effects = state.run(.workspace(.switchTo(slot: 2)))
        expectNoDifference(effects.compactMap { effect in effect[case: \.hideWindow]?.window.id }, [1])
        expectNoDifference(effects.compactMap { effect in effect[case: \.restoreWindow]?.window.id }, [3])
    }
}
