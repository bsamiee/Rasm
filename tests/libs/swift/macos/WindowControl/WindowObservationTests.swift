internal import AppKit
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import MacOSSPI
internal import Processes
internal import Tagged
internal import Testing

@testable internal import WindowControl
@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowObservationTests {
    private let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)

    private func observe(_ record: WindowRecord, after prior: WindowSnapshot? = nil) -> WindowSnapshot {
        let identity = prior.map { window in WindowIdentity(ownerPID: window.pid, process: window.process, title: nil, role: nil, subrole: nil, tabGroupID: window.tabGroupID, documentURL: nil) }
        let state = DesktopState([prior].compactMap(\.self))
        return WindowSnapshot(
            record, owned: .init(name: "Editor", bundleID: "com.example.Editor", isHidden: false), known: identity, on: primaryDisplay, in: state,
            prior: state.previousWindow(for: record, known: identity))
    }

    private func publicRecord(onscreen: Bool) -> WindowRecord {
        var record = WindowRecord(id: 1, ownerPID: 100, bounds: bounds, isOrderedIn: onscreen)
        record.hasPrivateMetadata = false
        return record
    }

    @Test(arguments: [WindowTags.sticky, .superSticky, [.sticky, .superSticky]]) func aWindowOnEverySpaceIsStickyByEitherTag(tags: WindowTags) {
        #expect(observe(WindowRecord(id: 1, ownerPID: 100, bounds: bounds, tags: tags)).isSticky)
    }

    @Test func aRecordWithoutPrivateDataKeepsWhatWasKnown() {
        let prior = WindowSnapshot(1, isSticky: true).with { window in (window.isMinimized, window.isFullscreen) = (true, true) }
        let observed = observe(publicRecord(onscreen: false), after: prior)
        expectNoDifference([observed.isMinimized, observed.isFullscreen, observed.isSticky], [true, true, true])
        expectNoDifference(observed.instance, prior.instance)
        expectNoDifference(observed.ownerConnection, prior.ownerConnection)
    }

    @Test func aWindowOnTheScreenIsNeitherMinimizedNorHidden() {
        let prior = WindowSnapshot(1).with { window in (window.isMinimized, window.isHidden) = (true, true) }
        let observed = observe(publicRecord(onscreen: true), after: prior)
        expectNoDifference([observed.isMinimized, observed.isHidden], [false, false])
    }

    @Test func anEditedTitleKeepsTheSameWindowAndLeavesItsSiblingAlone() {
        let original = WindowSnapshot(1, title: "Report")
        let sibling = WindowSnapshot(2, title: "Report")
        var state = DesktopState([original, sibling])
        _ = state.reduce(.windowsObserved([original.with { $0.title = "Report — Edited" }]))
        expectNoDifference(state.windows[1]?.instance, original.instance)
        expectNoDifference(state.windows[1]?.title, "Report — Edited")
        expectNoDifference(state.windows[2]?.title, "Report")
    }

    @Test(arguments: [true, false]) func aRuleDecidesStickinessForAsLongAsTheWindowStands(isSticky: Bool) {
        var state = DesktopState([])
        state.settings.rules = RuleMatcher(rules: [WindowRule(outcome: WindowRuleOutcome(stickyAcrossSpaces: isSticky), appBundlePattern: RulePattern(rawValue: "Editor$"))])
        let opened = WindowSnapshot(1, isSticky: !isSticky)
        _ = state.reduce(.windowsObserved([opened]))
        _ = state.reduce(.windowsObserved([opened.with { window in window.frame.origin.x += 40 }]))
        expectNoDifference(state.windows[1]?.isSticky, isSticky)
    }

    @Test(arguments: [(WindowTags(), WindowIdentity.TabGroupID?.none, true), (.minimized, nil, false), (WindowTags(), .init(rawValue: 3), false)]) func aWindowItsAppClosedAndKeptStaysOutOfSight(
        tags: WindowTags, tabGroupID: WindowIdentity.TabGroupID?, isHidden: Bool
    ) {
        let prior = WindowSnapshot(1).with { window in window.tabGroupID = tabGroupID }
        expectNoDifference(observe(WindowRecord(id: 1, ownerPID: 100, bounds: bounds, tags: tags, spaceIDs: []), after: prior).isHidden, isHidden)
    }

    @Test func aWindowThatComesForwardLeadsAndTheOthersKeepTheirOrder() {
        var state = DesktopState([])
        _ = state.reduce(.windowsObserved((1...4).map { id in WindowSnapshot(.init(rawValue: id)).with { window in window.stackingOrder = Int(id) } }))
        _ = state.reduce(.windowsReordered([3, 900, 1]))
        expectNoDifference(state.windows.values.sorted { lhs, rhs in lhs.stackingOrder < rhs.stackingOrder }.map(\.id), [3, 1, 2, 4])
        expectNoDifference(state.resolveWindow(for: .frontmost)?.id, 3)
    }

    @Test(arguments: [false, true]) func focusFollowsAPointerThatStaysOverAWindow(raises: Bool) throws {
        var policy = DesktopPolicy.standard
        var hover = HoverFocusPolicy()
        hover.raises = raises
        (policy.hoverFocus, policy.cursorFollowFocus) = (hover, true)
        let windows = [WindowSnapshot(1, frame: CGRect(x: 0, y: 40, width: 400, height: 400)), WindowSnapshot(2, pid: 200, frame: CGRect(x: 500, y: 40, width: 400, height: 400))]
        var state = DesktopState(windows, policy: policy)
        let second = try #require(state.windows[2])
        let move = { (x: CGFloat) in DesktopEvent.input(.pointerMoved(location: CGPoint(x: x, y: 100), timestamp: .zero)) }
        #expect(state.readsPointer)
        _ = state.reduce(move(600))
        expectNoDifference(state.timers, [])
        _ = state.reduce(move(601))
        expectNoDifference(state.timers, [.hoverFocus(2)])
        expectNoDifference(state.reduce(.hoverFocusDue(window: second, isReachable: false)), [])
        _ = state.reduce(move(602))
        expectNoDifference(state.reduce(.hoverFocusDue(window: second, isReachable: true)), [.focusWindow(window: second, sameAppHandoff: false, raises: raises)])
        expectNoDifference(state.focusedWindowID, 2)
        state.activeSpaceByDisplay[primaryDisplay.uuid] = 11
        _ = state.reduce(move(100))
        expectNoDifference(state.timers, [])
    }

    @Test func aDialogKeepsTheFocusFromAPointer() throws {
        var policy = DesktopPolicy.standard
        policy.hoverFocus = HoverFocusPolicy()
        let dialog = WindowSnapshot(1, frame: CGRect(x: 0, y: 40, width: 400, height: 400)).with { window in window.subrole = NSAccessibility.Subrole.dialog.rawValue }
        var state = DesktopState([dialog, WindowSnapshot(2, frame: CGRect(x: 500, y: 40, width: 400, height: 400))], policy: policy)
        [600.0, 601].forEach { x in _ = state.reduce(.input(.pointerMoved(location: CGPoint(x: x, y: 100), timestamp: .zero))) }
        expectNoDifference(state.reduce(.hoverFocusDue(window: try #require(state.windows[2]), isReachable: true)), [])
        expectNoDifference(state.focusedWindowID, 1)
    }
}
