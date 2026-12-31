internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Tagged
internal import Testing

@testable internal import WindowControl

// --- [VALUES] --------------------------------------------------------------------------

private let rightHalf = CGRect(x: 960, y: 40, width: 960, height: 1_040)
private let topLeft = CGRect(x: 0, y: 40, width: 960, height: 520)

// --- [TESTS] ---------------------------------------------------------------------------

struct ZoneTests {
    @Test(
        arguments: [(3, 1, ["Columns", nil], ["Columns"]), (3, 2, ["Rows", "Columns"], ["Columns"]), (3, nil, ["Columns", nil], ["Columns"]), (5, 1, ["Rows", nil], [])]
            as [(Int, Display.ID?, [String?], [String])]) func aNumberKeyPutsItsLayoutOnTheChosenDisplayAndNamesIt(key: Int, display: Display.ID?, layouts: [String?], named: [String])
    {
        var state = DesktopFixtures.zoned()
        state.run(.zones(.assign(layout: ZoneLayout(name: "Rows", kind: .rows(count: 2), quickHotkey: 4), surface: DesktopFixtures.surface)))
        expectNoDifference(state.run(.zones(.quickSwitch(hotkey: key, displayID: display))).toasts, named)
        expectNoDifference(state.displays.map { display in state.zones.layout(for: state.surfaceKey(for: display))?.name }, layouts)
    }

    @Test(arguments: [(false, [1, 2, 3]), (true, [2, 1, 3])] as [(Bool, [WindowSnapshot.ID?])]) func cyclingAZoneGoesOverTheWindowsStillInIt(reverse: Bool, expected: [WindowSnapshot.ID?]) {
        let ids: [WindowSnapshot.ID] = [1, 2, 3, 4]
        var state = DesktopFixtures.zoned(ids.map { id in DesktopFixtures.makeWindow(id: id) })
        ids.forEach { id in state.perform(.execute(command: .place(.zone(index: 0)), target: .window(id: id))) }
        state.perform(.execute(command: .place(.zone(index: 1)), target: .window(id: 4)))
        let focused = (1...3).map { _ in
            state.run(.zones(.cycleTab(surface: DesktopFixtures.surface, zoneIndex: 0, reverse: reverse)))
            return state.focusedWindowID
        }
        expectNoDifference(focused, expected)
    }

    @Test(arguments: [("com.example.Browser", rightHalf), ("com.example.Docs", CGRect(x: 50, y: 50, width: 300, height: 300))]) func aNewWindowOpensInTheZoneItsAppUsedLast(
        bundleID: String, expected: CGRect
    ) {
        var state = DesktopFixtures.zoned([DesktopFixtures.makeWindow(id: 1, bundleID: "com.example.Browser")])
        state.perform(.execute(command: .place(.zone(index: 1)), target: .window(id: 1)))
        _ = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 3, bundleID: bundleID, frame: CGRect(x: 50, y: 50, width: 300, height: 300))))
        expectNoDifference(state.windows[3]?.frame, expected)
    }

    @Test(arguments: [(true, CGRect(x: 760, y: 410, width: 400, height: 300)), (false, CGRect(x: 2_000, y: 100, width: 400, height: 300))]) func aNewWindowOpensInTheMiddleOfTheDisplayInUseWhereAsked(
        follows: Bool, expected: CGRect
    ) {
        var policy = DesktopPolicy.standard
        policy.openWindowOnActiveMonitor = follows
        var state = DesktopFixtures.makeState(policy: policy)
        _ = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 4, frame: CGRect(x: 2_000, y: 100, width: 400, height: 300), displayID: 2, spaceID: 20)))
        expectNoDifference(state.windows[4]?.frame, expected)
    }

    @Test func windowsKeepTheirZoneOrTheirShareOfADisplayThatShrinks() {
        var state = DesktopFixtures.zoned([DesktopFixtures.makeWindow(id: 1, bundleID: "com.example.Browser"), DesktopFixtures.makeWindow(id: 2, bundleID: "com.example.Docs", frame: topLeft)])
        state.perform(.execute(command: .place(.zone(index: 1)), target: .window(id: 1)))
        let display = Display(
            configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1_280, height: 800), uuid: DesktopFixtures.primaryUUID, isMain: true),
            usableBounds: CGRect(x: 0, y: 40, width: 1_280, height: 760))
        let effects = state.reduce(.displaysChanged(displays: [display], activeDisplayID: 1, spacesByDisplay: [DesktopFixtures.primaryUUID: 10]))
        expectNoDifference(effects.written, [1: CGRect(x: 640, y: 40, width: 640, height: 760), 2: CGRect(x: 0, y: 40, width: 640, height: 380)])
    }

    @Test func zoneEditorCommitsUpdatedLayout() {
        var state = DesktopFixtures.makeState()

        state.run(.zones(.edit(surface: DesktopFixtures.surface)))
        expectNoDifference(state.overlays.panel?.zoneEditor?.surface, DesktopFixtures.surface)

        let edited = ZoneLayout(name: "Priority Focus", kind: .priorityGrid(count: 3), spacing: 12, quickHotkey: 1)
        state.run(.zones(.assign(layout: edited, surface: DesktopFixtures.surface)))

        expectNoDifference(state.interactionMode, .idle)
        expectNoDifference(state.zones.layout(for: DesktopFixtures.surface)?.id, edited.id)
    }
}
