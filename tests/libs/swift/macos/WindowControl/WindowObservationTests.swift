internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Tagged
internal import Testing

@testable internal import WindowControl
@testable internal import WindowServer

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowObservationTests {
    private let bounds = CGRect(x: 100, y: 100, width: 800, height: 600)

    private func observe(_ record: WindowRecord, after prior: WindowSnapshot? = nil) -> WindowSnapshot {
        WindowSnapshot(record, owned: ("Editor", "com.example.Editor", false), known: nil, on: DesktopFixtures.primaryDisplay, in: DesktopFixtures.makeState(windows: [prior].compactMap(\.self)))
    }

    private func publicRecord(onscreen: Bool) -> WindowRecord {
        var record = WindowRecord(id: 1, ownerPID: 100, bounds: bounds, attributes: onscreen ? 1 << 1 : 0)
        record.hasPrivateMetadata = false
        return record
    }

    @Test(arguments: [WindowTags.sticky, .superSticky, [.sticky, .superSticky]]) func aWindowOnEverySpaceIsStickyByEitherTag(tags: WindowTags) {
        #expect(observe(WindowRecord(id: 1, ownerPID: 100, bounds: bounds, tags: tags)).isSticky)
    }

    @Test func aRecordWithoutPrivateDataKeepsWhatWasKnown() {
        let prior = DesktopFixtures.makeWindow(id: 1, isSticky: true).with { window in (window.isMinimized, window.isFullscreen) = (true, true) }
        let observed = observe(publicRecord(onscreen: false), after: prior)
        expectNoDifference([observed.isMinimized, observed.isFullscreen, observed.isSticky], [true, true, true])
    }

    @Test func aWindowOnTheScreenIsNeitherMinimizedNorHidden() {
        let prior = DesktopFixtures.makeWindow(id: 1).with { window in (window.isMinimized, window.isHidden) = (true, true) }
        let observed = observe(publicRecord(onscreen: true), after: prior)
        expectNoDifference([observed.isMinimized, observed.isHidden], [false, false])
    }
    @Test(arguments: [true, false]) func aRuleDecidesStickinessForAsLongAsTheWindowStands(isSticky: Bool) {
        var state = DesktopFixtures.makeState()
        state.rules = RuleMatcher(rules: [WindowRule(outcome: WindowRuleOutcome(stickyAcrossSpaces: isSticky), appBundlePattern: RulePattern(rawValue: "Editor$"))])
        let opened = DesktopFixtures.makeWindow(id: 1, isSticky: !isSticky)
        _ = state.reduce(.windowObserved(opened))
        _ = state.reduce(.windowObserved(opened.with { window in window.frame.origin.x += 40 }))
        expectNoDifference(state.windows[1]?.isSticky, isSticky)
    }

    @Test(arguments: [(WindowTags(), String?.none, true), (.minimized, nil, false), (WindowTags(), "tabs", false)]) func aWindowItsAppClosedAndKeptStaysOutOfSight(
        tags: WindowTags, tabGroupID: String?, isHidden: Bool
    ) {
        let prior = DesktopFixtures.makeWindow(id: 1).with { window in window.tabGroupID = tabGroupID }
        expectNoDifference(observe(WindowRecord(id: 1, ownerPID: 100, bounds: bounds, tags: tags), after: prior).isHidden, isHidden)
    }

    @Test func aWindowThatComesForwardLeadsAndTheOthersKeepTheirOrder() {
        var state = DesktopFixtures.makeState()
        _ = state.reduce(.windowsObserved((1...4).map { id in DesktopFixtures.makeWindow(id: .init(rawValue: id)).with { window in window.stackingOrder = Int(id) } }))
        _ = state.reduce(.windowsReordered([3, 900, 1]))
        expectNoDifference(state.windows.values.sorted { lhs, rhs in lhs.stackingOrder < rhs.stackingOrder }.map(\.id), [3, 1, 2, 4])
        expectNoDifference(state.resolveWindow(for: .frontmost)?.id, 3)
    }
}
