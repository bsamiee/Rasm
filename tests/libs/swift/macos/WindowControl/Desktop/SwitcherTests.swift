internal import CasePathsCore
internal import Containers
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import OrderedCollections
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [VALUES] --------------------------------------------------------------------------

private let listed = [
    WindowSnapshot(1, pid: 101, bundleID: "com.apple.Safari", appName: "Safari", title: "Docs", mruRank: 2).with { window in (window.creationRank, window.isMinimized) = (1, true) },
    WindowSnapshot(2, pid: 102, bundleID: "com.mitchellh.ghostty", appName: "Ghostty", title: "Build", mruRank: 0).with { window in window.creationRank = 4 },
    WindowSnapshot(3, pid: 103, bundleID: "com.apple.Preview", appName: "Preview", title: "Diagram", displayID: 2, spaceID: 20, mruRank: 1).with { window in
        (window.creationRank, window.isFullscreen) = (3, true)
    }, WindowSnapshot(4, pid: 102, bundleID: "com.mitchellh.ghostty", appName: "Ghostty", title: "Shell", mruRank: 3).with { window in (window.creationRank, window.isHidden) = (2, true) }
]

// --- [TESTS] ---------------------------------------------------------------------------

struct SwitcherTests {
    private let listedDesktop = DesktopState(listed, focusedWindowID: 2)

    // --- [LISTING]

    @Test(
        arguments: [
            ([], .recentlyUsed, "", [2, 3, 1, 4]), ([], .alphabetical, "", [2, 4, 3, 1]), ([], .creationOrder, "", [1, 4, 3, 2]), ([], .spaceOrder, "", [2, 1, 4, 3]),
            ([.activeApp], .recentlyUsed, "", [2, 4]), ([.activeSpace], .recentlyUsed, "", [2, 1, 4]), ([.activeDisplay], .recentlyUsed, "", [2, 1, 4]),
            ([.notMinimized], .recentlyUsed, "", [2, 3, 4]), ([.notHidden], .recentlyUsed, "", [2, 3, 1]), ([.notFullscreen], .recentlyUsed, "", [2, 1, 4]),
            ([.activeSpace, .notHidden], .alphabetical, "", [2, 1]), ([.minimized], .recentlyUsed, "", [1]), ([.hidden], .recentlyUsed, "", [4]), ([.fullscreen], .recentlyUsed, "", [3]),
            ([], .recentlyUsed, "Diagram", [3])
        ] as [(Set<SwitcherFilter.Condition>, SwitcherProfile.Order, String, [WindowSnapshot.ID])]) func aProfileListsTheWindowsItAsksForInItsOrder(
            conditions: Set<SwitcherFilter.Condition>, order: SwitcherProfile.Order, query: String, expected: [WindowSnapshot.ID]
        )
    {
        let profile = SwitcherProfile(slot: 1, title: "Windows", filter: SwitcherFilter(conditions: conditions), order: order)
        let state = SwitcherState(profile, query: query, input: .init(session: 1), displayID: nil, in: listedDesktop)
        expectNoDifference(state.groups.map(\.representative.window?.id), expected.map(Optional.some))
    }

    @Test(
        arguments: [
            (SwitcherFilter(includedBundleIDs: ["com.mitchellh.ghostty"]), [2, 4]), (SwitcherFilter(displayIDs: [secondaryDisplay.uuid]), [3]),
            (SwitcherFilter(spaceIDs: [primarySurface.spaceID]), [2, 1, 4]), (SwitcherFilter(includedBundleIDs: []), [])
        ] as [(SwitcherFilter, [WindowSnapshot.ID])]) func aProfileListsOnlyTheAppsDisplaysAndSpacesItNames(filter: SwitcherFilter, expected: [WindowSnapshot.ID])
    {
        let state = SwitcherState(SwitcherProfile(title: "Named", filter: filter), query: "", input: .init(session: 1), displayID: nil, in: listedDesktop)
        expectNoDifference(state.groups.map(\.representative.window?.id), expected.map(Optional.some))
    }

    @Test func aReversedProfileListsTheOldestWindowFirst() {
        let state = SwitcherState(SwitcherProfile(title: "Oldest", direction: .reverse), query: "", input: .init(session: 1), displayID: nil, in: listedDesktop)
        expectNoDifference(state.groups.map(\.representative.window?.id), [4, 1, 3, 2])
    }

    @Test func switcherTabGroupIdentityCannotCollideWithStandaloneWindowIDsOrOtherApps() {
        let windows = [
            WindowSnapshot(1, bundleID: "a", appName: "A", title: "Tab", mruRank: 3).with { window in window.tabGroupID = .init(rawValue: 3) },
            WindowSnapshot(2, bundleID: "a", appName: "A", title: "Recent Tab", mruRank: 1).with { window in window.tabGroupID = .init(rawValue: 3) },
            WindowSnapshot(3, bundleID: "a", appName: "A", title: "Standalone", mruRank: 2),
            WindowSnapshot(4, bundleID: "b", appName: "B", title: "Other App Tab", mruRank: 4).with { window in window.tabGroupID = .init(rawValue: 3) }
        ]
        let profile = SwitcherProfile(slot: 1, title: "Tabs", filter: SwitcherFilter(grouping: .tab))
        let state = SwitcherState(profile, query: "", input: .init(session: 1), displayID: nil, in: DesktopState(windows))
        expectNoDifference(state.groups.map(\.representative.window?.id), [2, 3, 4])
        expectNoDifference(state.groups.map(\.count), [2, 1, 1])
        expectNoDifference(state.selectedCandidate?.window?.id, 2)
    }

    @Test(arguments: SwitcherProfile.Order.allCases) func anAppWithoutAWindowStandsBehindTheWindows(order: SwitcherProfile.Order) {
        var desktop = DesktopState([WindowSnapshot(1, mruRank: 2), WindowSnapshot(2, mruRank: 1)])
        desktop.applications = [SwitcherApplication(pid: 7, name: "Notes", bundleID: "com.example.Notes", isHidden: false)]
        let profile = SwitcherProfile(slot: 1, title: "All", filter: SwitcherFilter(includeWindowlessApps: true), order: order)
        let state = SwitcherState(profile, query: "", input: .init(session: 1), displayID: nil, in: desktop)
        expectNoDifference(state.groups.count, 3)
        expectNoDifference(state.groups.last?.representative.application?.pid, 7)
    }

    @Test func groupedSwitcherSearchFindsMatchingNonrepresentativeWindowAfterFiltering() {
        let windows = [
            WindowSnapshot(1, bundleID: "a", appName: "A", title: "Notes", mruRank: 1), WindowSnapshot(2, bundleID: "a", appName: "A", title: "Budget", mruRank: 2),
            WindowSnapshot(3, bundleID: "a", appName: "A", title: "Budget Hidden", mruRank: 0).with { window in window.isHidden = true },
            WindowSnapshot(4, bundleID: "b", appName: "B", title: "Budget", mruRank: 0)
        ]
        let profile = SwitcherProfile(slot: 2, title: "Apps", filter: SwitcherFilter(conditions: [.activeApp, .notHidden], grouping: .app))
        let state = SwitcherState(profile, query: "Budget", input: .init(session: 1), displayID: nil, in: DesktopState(windows))
        expectNoDifference(state.groups.map(\.representative.window?.id), [2])
        expectNoDifference(state.groups.map(\.count), [2])
    }

    @Test func theSwitcherCountsTheDesktopsOfADisplayAsMissionControlDoes() {
        let windows = [WindowSnapshot(1, spaceID: 412), WindowSnapshot(2, displayID: 2, spaceID: 20), WindowSnapshot(3, spaceID: 9).with { window in window.isFullscreen = true }]
        var desktop = DesktopState(windows)
        desktop.managedSurfaces = [primarySurface, secondarySurface, ZoneSurfaceKey(displayUUID: primaryDisplay.uuid, spaceID: 412)]
        let state = SwitcherState(SwitcherProfile(slot: 1, title: "All"), query: "", input: .init(session: 1), displayID: nil, in: desktop)
        expectNoDifference(windows.map { window in state.desktop(of: .window(window)) }, [.ordinal(2), nil, .fullscreen])
    }

    // --- [SESSION]

    @Test func clearingAQueryRestoresAllCandidatesAndKeepsTheSelection() throws(any Error) {
        var state = listedDesktop
        state.run(.switcher(.open(slot: 1)))
        let panel = try #require(state.overlays.panel?.switcher)
        let original = panel.groups.map(\.count)
        let actions: [SwitcherEvent.Action] = [.query("Shell", ordinal: 1), .navigate(.next), .query("", ordinal: 2)]
        actions.forEach { action in _ = state.reduce(.input(.switcher(.acted(action, from: .panel(panel.id))))) }
        let restored = try #require(state.overlays.panel?.switcher)
        expectNoDifference(restored.groups.map(\.count), original)
        expectNoDifference(restored.selectedCandidate?.window?.id, 4)
        expectNoDifference(restored.queryOrdinal, 2)
    }

    @Test func anotherProfileOpensInTheSamePanelWithTheSameSearch() throws {
        var state = listedDesktop
        state.run(.switcher(.open(slot: 1)))
        let first = try #require(state.overlays.panel?.switcher)
        _ = state.reduce(.input(.switcher(.acted(.query("Shell", ordinal: 1), from: .panel(first.id)))))
        _ = state.reduce(.input(.switcher(.acted(.query("Other", ordinal: 2), from: .panel(first.id &+ 1)))))
        _ = state.reduce(.input(.switcher(.acted(.query("Previous", ordinal: 0), from: .panel(first.id)))))
        _ = state.reduce(.input(.switcher(.acted(.query("Duplicate", ordinal: 1), from: .panel(first.id)))))
        expectNoDifference(state.overlays.panel?.switcher?.query, "Shell")
        expectNoDifference(state.overlays.panel?.switcher?.queryOrdinal, 1)
        state.run(.switcher(.open(slot: 2)))
        let second = try #require(state.overlays.panel?.switcher)
        expectNoDifference(second.id, first.id)
        expectNoDifference(second.groups.map(\.representative.window?.id), [4])
    }

    @Test func aCommandInTheSwitcherActsOnTheWindowChosenThere() {
        var state = listedDesktop
        state.run(.switcher(.open(slot: 1)))
        state.run(.switcher(.move(direction: .next)))
        expectNoDifference(state.run(.switcher(.perform(.close))), [.performSystemCommand(window: listed[2], command: .close)])
    }

    @Test func aWindowStaysChosenWhileTheListChangesAroundIt() throws {
        var state = listedDesktop
        state.run(.switcher(.open(slot: 1)))
        state.run(.switcher(.move(direction: .next)))
        _ = state.reduce(.windowsObserved([WindowSnapshot(9, pid: 109, mruRank: -1)]))
        let switcher = try #require(state.overlays.panel?.switcher)
        expectNoDifference(switcher.groups.map(\.representative.window?.id), [9, 2, 3, 1, 4])
        expectNoDifference(switcher.selectedCandidate?.window?.id, 3)
    }

    @Test(arguments: [true, false]) func aPanelPressFollowsAReorderButNeverAReusedWindowNumber(replaced: Bool) throws(any Error) {
        let original = WindowSnapshot(2, pid: 102, mruRank: 2)
        var state = DesktopState([WindowSnapshot(1, pid: 101), original])
        state.run(.switcher(.open(slot: 1)))
        let panel = try #require(state.overlays.panel?.switcher)
        let held = SwitcherEvent.acted(.activate(SwitcherCandidate.window(original).target), from: .panel(panel.id))
        _ = state.reduce(.windowsObserved([WindowSnapshot(3, pid: 103, mruRank: -1)]))
        _ = state.reduce(.windowsObserved([replaced ? WindowSnapshot(2, pid: 104) : original]))
        expectNoDifference(state.reduce(.input(.switcher(held))).focused, replaced ? [] : [2])
    }

    @Test(arguments: [(SwitcherEvent.Action.commit, [2]), (.cancel, [])] as [(SwitcherEvent.Action, [WindowSnapshot.ID])]) func theSwitcherClosesAndOnlyACommitMovesTheFocus(
        ending: SwitcherEvent.Action, focused: [WindowSnapshot.ID]
    ) throws {
        var state = DesktopState([WindowSnapshot(1, pid: 101), WindowSnapshot(2, pid: 102, mruRank: 2)])
        state.run(.switcher(.open(slot: 1)))
        state.run(.switcher(.move(direction: .next)))
        let session = try #require(state.overlays.panel?.switcher?.id)
        expectNoDifference(state.reduce(.input(.switcher(.acted(.commit, from: .panel(session &+ 1))))).focused, [])
        expectNoDifference(state.overlays.panel?.switcher?.id, session)
        expectNoDifference(state.reduce(.input(.switcher(.acted(ending, from: .panel(session))))).focused, focused)
        expectNoDifference(state.focusedWindowID, focused.first ?? 1)
        expectNoDifference(state.overlays.panel, nil)
    }
}
