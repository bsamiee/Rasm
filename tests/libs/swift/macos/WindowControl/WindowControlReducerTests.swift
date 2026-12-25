internal import CasePaths
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Keyboard
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowControlReducerTests {

    // --- [PLACEMENT]

    @Test func placesWindowInLeftHalfRecordsUndoUpdatesFocusBorderAndRestoresInitial() {
        let initialFrame = CGRect(x: 200, y: 180, width: 700, height: 500)
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1, frame: initialFrame)])

        let snapEffects = state.reduce(.execute(command: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2))), target: .focused))
        let expectedLeft = CGRect(x: 0, y: 40, width: 960, height: 1_040)
        expectNoDifference(state.windows[1]?.frame, expectedLeft)
        let placement = WindowPlacement(.region(rect: WindowPlacement.gridRegion(columns: 2)), in: DesktopFixtures.primaryDisplay.usableBounds)
        #expect(snapEffects.contains(.writeFrames([FrameWriteRequest(windowID: 1, pid: 100, targetFrame: expectedLeft, placement: placement)])))
        expectNoDifference(state.overlays.border?.frame, expectedLeft)

        let undoEffects = state.reduce(.execute(command: .undo))
        expectNoDifference(state.windows[1]?.frame, initialFrame)
        #expect(undoEffects.contains(.writeFrames([FrameWriteRequest(windowID: 1, pid: 100, targetFrame: initialFrame)])))
        expectNoDifference(state.overlays.border?.frame, initialFrame)

        _ = state.reduce(.execute(command: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, column: 1)))))
        _ = state.reduce(.execute(command: .initial))
        expectNoDifference(state.windows[1]?.frame, initialFrame)
    }

    @Test func cyclesForwardReversesWithShiftAndRecordsBindingSequenceOrigin() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 7)])
        let originID = UUID(uuidString: "55555555-5555-5555-5555-555555555555") ?? UUID()
        let cycle: WindowCommand = .cycle(
            id: "halves",
            steps: [
                .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2))), .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, column: 1))),
                .place(action: .region(rect: WindowPlacement.gridRegion()))
            ], reverseOnShift: true)
        let shortcut = SystemShortcut(keyCode: 4, modifiers: [.command, .option])
        state.bindings = BindingStore(bindings: [BindingLink(trigger: shortcut, command: cycle, sequenceOriginID: originID)])

        _ = state.reduce(.input(.keyChord(shortcut)))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 0, y: 40, width: 960, height: 1_040))
        expectNoDifference(state.cycles[7]?.cursors["halves"]?.origin, originID)

        _ = state.reduce(.execute(command: cycle))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))

        _ = state.reduce(.execute(command: cycle, shiftHeld: true))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 0, y: 40, width: 960, height: 1_040))

        _ = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 7, pid: 200)))
        _ = state.reduce(.execute(command: cycle, target: .window(id: 7)))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 0, y: 40, width: 960, height: 1_040))
    }

    @Test func runsAChordPressedWithCapsLockOn() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 7)])
        let left = BindingLink(trigger: SystemShortcut(keyCode: 4, modifiers: [.command]), command: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2))))
        state.bindings = BindingStore(bindings: [left])
        _ = state.reduce(.input(.keyChord(SystemShortcut(keyCode: 4, modifiers: [.command], capsLock: true))))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 0, y: 40, width: 960, height: 1_040))
    }

    @Test func pairedCommandSelectsOppositeWhenShiftHeld() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 3)])
        let paired: WindowCommand = .paired(
            primary: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2))), opposite: .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, column: 1))))

        _ = state.reduce(.execute(command: paired, shiftHeld: true))
        expectNoDifference(state.windows[3]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))
    }

    @Test func fillActionWithEmptyObstaclesAvoidsVisibleSiblingWindows() {
        let obstacle = DesktopFixtures.makeWindow(id: 1, frame: CGRect(x: 0, y: 40, width: 960, height: 1_040))
        let target = DesktopFixtures.makeWindow(id: 2, frame: CGRect(x: 100, y: 100, width: 400, height: 300))
        var state = DesktopFixtures.makeState(windows: [obstacle, target], focusedWindowID: 2)

        _ = state.reduce(.execute(command: .place(action: .fill(avoiding: [])), target: .focused))
        expectNoDifference(state.windows[2]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))
    }

    @Test func groupCommandsLeaveBackgroundWorkspacesAlone() throws {
        let hidden = DesktopFixtures.makeWindow(id: 2, frame: CGRect(x: 0, y: 40, width: 960, height: 1_040))
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1), hidden])
        let other = try #require(state.workspaceKey(for: 10, slot: 2))
        _ = state.reduce(.execute(command: .workspace(action: .moveWindow(workspace: other)), target: .window(id: hidden.id)))
        let minimizing = state.reduce(.execute(command: .system(command: .minimizeOthers)))
        #expect(minimizing.isEmpty)

        _ = state.reduce(.execute(command: .place(action: .fill(avoiding: []))))
        expectNoDifference(state.windows[1]?.frame, DesktopFixtures.primaryDisplay.usableBounds)
        _ = state.reduce(.execute(command: .tileAll(columns: 1)))
        expectNoDifference(state.windows[1]?.frame, DesktopFixtures.primaryDisplay.usableBounds)
        expectNoDifference(state.windows[2]?.frame, hidden.frame)
    }

    @Test func minimizeOthersTargetsEveryOtherVisibleWindowOnSameSpace() {
        let focused = DesktopFixtures.makeWindow(id: 1, pid: 101, spaceID: 10)
        let siblingA = DesktopFixtures.makeWindow(id: 2, pid: 102, bundleID: "com.example.B", spaceID: 10, mruRank: 2)
        let siblingB = DesktopFixtures.makeWindow(id: 3, pid: 103, bundleID: "com.example.C", spaceID: 10, mruRank: 3)
        let otherSpace = DesktopFixtures.makeWindow(id: 4, pid: 104, bundleID: "com.example.D", spaceID: 20, mruRank: 4)
        var state = DesktopFixtures.makeState(windows: [focused, siblingA, siblingB, otherSpace], focusedWindowID: 1)

        let effects = state.reduce(.execute(command: .system(command: .minimizeOthers), target: .focused))
        expectNoDifference(effects, [.performSystemCommand(windowID: 2, pid: 102, command: .minimize), .performSystemCommand(windowID: 3, pid: 103, command: .minimize)])
    }

    @Test func movesWindowToNextDisplayProportionallyAndUpdatesSpaceID() {
        let leftHalf = CGRect(x: 0, y: 40, width: 960, height: 1_040)
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 5, frame: leftHalf)])

        _ = state.reduce(.execute(command: .display(selector: .next)))
        expectNoDifference(state.windows[5]?.displayID, 2)
        expectNoDifference(state.windows[5]?.spaceID, 20)
        expectNoDifference(state.windows[5]?.frame, CGRect(x: 1_920, y: 40, width: 720, height: 860))
    }

    @Test func transitioningDisplayDoesNotAdoptAnotherDisplaysSpace() {
        var state = DesktopFixtures.makeState()
        _ = state.reduce(.displaysChanged(displays: state.displays, activeDisplayID: state.activeDisplayID, spacesByDisplay: [DesktopFixtures.secondaryUUID: 20]))
        expectNoDifference(state.activeSpaceID, nil)
        expectNoDifference(state.activeWorkspace, nil)
    }

    @Test func cooperativeResizeAdjustsAdjacentSibling() {
        let left = DesktopFixtures.makeWindow(id: 1, frame: CGRect(x: 0, y: 40, width: 960, height: 1_040))
        let right = DesktopFixtures.makeWindow(id: 2, frame: CGRect(x: 960, y: 40, width: 960, height: 1_040))
        var state = DesktopFixtures.makeState(windows: [left, right])

        let effects = state.reduce(.cooperativeResize(windowID: 1, proposedFrame: CGRect(x: 0, y: 40, width: 1_200, height: 1_040)))
        expectNoDifference(state.windows[1]?.frame, CGRect(x: 0, y: 40, width: 1_200, height: 1_040))
        expectNoDifference(state.windows[2]?.frame, CGRect(x: 1_200, y: 40, width: 720, height: 1_040))
        #expect(!effects.isEmpty)

        let upperLeft = DesktopFixtures.makeWindow(id: 1, frame: CGRect(x: 0, y: 40, width: 960, height: 520))
        let upperRight = DesktopFixtures.makeWindow(id: 2, frame: CGRect(x: 960, y: 40, width: 960, height: 520))
        let lowerLeft = DesktopFixtures.makeWindow(id: 3, frame: CGRect(x: 0, y: 560, width: 960, height: 520))
        let lowerRight = DesktopFixtures.makeWindow(id: 4, frame: CGRect(x: 960, y: 560, width: 960, height: 520))
        state = DesktopFixtures.makeState(windows: [upperLeft, upperRight, lowerLeft, lowerRight])
        let edges: DragKind = .resize(edges: [.right, .down])
        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 1, cursor: CGPoint(x: 960, y: 560), phase: .began, dragKind: edges, isModifierDrag: true))))
        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 1, cursor: CGPoint(x: 1_100, y: 650), phase: .changed, dragKind: edges, isModifierDrag: true))))
        expectNoDifference(state.windows[1]?.frame, CGRect(x: 0, y: 40, width: 1_100, height: 610))
        expectNoDifference(state.windows[4]?.frame, CGRect(x: 1_100, y: 650, width: 820, height: 430))
        #expect(state.histories.isEmpty)

        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 1, cursor: CGPoint(x: 1_020, y: 620), phase: .ended, dragKind: edges, isModifierDrag: true))))
        expectNoDifference(state.windows[1]?.frame, CGRect(x: 0, y: 40, width: 1_020, height: 580))
        expectNoDifference(state.windows[2]?.frame, CGRect(x: 1_020, y: 40, width: 900, height: 520))
        expectNoDifference(state.windows[3]?.frame, CGRect(x: 0, y: 620, width: 960, height: 460))
        expectNoDifference(state.windows[4]?.frame, CGRect(x: 1_020, y: 620, width: 900, height: 460))
        expectNoDifference(state.histories[1]?.undoStack, [upperLeft.frame])
        expectNoDifference(state.histories[4]?.undoStack, [lowerRight.frame])
        expectNoDifference(state.interactionMode, .idle)
    }

    // --- [INTERACTION_MODES]

    @Test func radialMenuLifecycleSupportsLeftClickCycleAdvanceAndConcentricRings() {
        let cycleCommand: WindowCommand = .cycle(
            id: "right-widths",
            steps: [
                .place(action: .region(rect: WindowPlacement.gridRegion(columns: 2, column: 1))), .place(action: .region(rect: WindowPlacement.gridRegion(columns: 3, column: 2))),
                .place(action: .region(rect: WindowPlacement.gridRegion(columns: 3, column: 1, columnSpan: 2)))
            ], reverseOnShift: true)
        var slotCommands = DesktopPolicy.standard.radialSlotCommands
        slotCommands[2] = cycleCommand
        var policy = DesktopPolicy.standard
        policy.radialSlotCommands = slotCommands
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 11)], policy: policy)
        let origin = CGPoint(x: 600, y: 500)

        _ = state.reduce(.input(.modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, cursorLocation: origin))))
        expectNoDifference(state.overlays.panel?.radial?.selection, policy.radialCenterCommand)
        expectNoDifference(state.overlays.preview?.zoneRects, [DesktopFixtures.primaryDisplay.usableBounds])

        _ = state.reduce(.input(.pointerMoved(location: CGPoint(x: origin.x + 50, y: origin.y), timestamp: .zero)))
        expectNoDifference(state.overlays.panel?.radial?.canAdvance, true)
        expectNoDifference(state.overlays.preview?.zoneRects, [CGRect(x: 960, y: 40, width: 960, height: 1_040)])

        _ = state.reduce(.input(.radialCycleAdvance))
        expectNoDifference(state.overlays.preview?.zoneRects, [CGRect(x: 1_280, y: 40, width: 640, height: 1_040)])

        _ = state.reduce(.input(.pointerMoved(location: CGPoint(x: origin.x + 90, y: origin.y), timestamp: .zero)))
        _ = state.reduce(.input(.modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .ended))))
        expectNoDifference(state.interactionMode, .idle)
        expectNoDifference(state.overlays, DesktopOverlays(border: state.windows[11]))
        expectNoDifference(state.windows[11]?.frame.width, 640)
    }

    @Test func dragSessionPreservesRuleOpacityAndCommitsSpannedZone() {
        let surface = ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10)
        let threeCols = ZoneLayout(name: "Three Columns", kind: .columns(count: 3), spacing: 0)
        let span = ZonePreview(layoutID: threeCols.id, zoneIndices: [0, 1], frame: CGRect(x: 0, y: 40, width: 1_280, height: 1_040))
        var policy = DesktopPolicy.standard
        policy.dragOpacity = 0.6
        policy.makeDraggedWindowTransparent = true
        policy.restoreWindowFrameOnDrag = true
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 15, frame: CGRect(x: 0, y: 40, width: 960, height: 1_040), opacity: 0.85)], policy: policy)
        state.histories[15] = WindowHistory(from: CGRect(x: 100, y: 120, width: 600, height: 500), in: DesktopFixtures.primaryDisplay.usableBounds)
        state.histories[15]?.record(CGRect(x: 0, y: 40, width: 960, height: 1_040))
        state.zones = state.zones.registering(threeCols).assigning(threeCols.id, to: surface)

        let beginEffects = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 15, cursor: CGPoint(x: 200, y: 300), phase: .began, multiZoneSpanningRequested: true))))
        #expect(state.interactionMode.is(\.dragging))
        #expect(beginEffects.contains(.setWindowAlpha(windowID: 15, alpha: 0.6)))
        expectNoDifference(state.windows[15]?.frame.size, CGSize(width: 600, height: 500))

        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 15, cursor: CGPoint(x: 960, y: 300), phase: .changed, multiZoneSpanningRequested: true, zonePreview: span))))
        expectNoDifference(state.overlays.preview?.target, span.frame)

        let endEffects = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 15, cursor: CGPoint(x: 960, y: 300), phase: .ended, multiZoneSpanningRequested: true, zonePreview: span))))
        expectNoDifference(state.interactionMode, .idle)
        #expect(endEffects.contains(.setWindowAlpha(windowID: 15, alpha: 0.85)))
        expectNoDifference(state.overlays.preview, nil)
        expectNoDifference(state.windows[15]?.frame, span.frame)
    }

    @Test func switcherSwitchesProfilesWithoutFlickerFiltersPerformsInlineActionAndFocuses() throws {
        let first = DesktopFixtures.makeWindow(id: 1, pid: 101, bundleID: "com.example.Alpha", appName: "Alpha", title: "Notes", mruRank: 1)
        let second = DesktopFixtures.makeWindow(id: 2, pid: 102, bundleID: "com.example.Beta", appName: "Beta", title: "Terminal", mruRank: 2)
        var state = DesktopFixtures.makeState(windows: [first, second], focusedWindowID: 1)

        _ = state.reduce(.execute(command: .switcherOpen(slot: 1)))
        let opened = try #require(state.overlays.panel?.switcher)

        _ = state.reduce(.execute(command: .switcherOpen(slot: 2)))
        expectNoDifference(state.overlays.panel?.switcher?.id, opened.id)
        expectNoDifference(state.overlays.panel?.switcher?.items.map(\.id), [.window(1)])

        _ = state.reduce(.execute(command: .switcherOpen(slot: 1)))
        let session = try #require(state.interactionMode[case: \.switcher]?.id)
        _ = state.reduce(.switcherInteraction(session: session, action: .query("Term")))
        let current = try #require(state.interactionMode[case: \.switcher])
        expectNoDifference(current.items.map(\.id), [.window(2)])

        let inlineEffects = state.reduce(.execute(command: .switcherAction(action: .minimize)))
        expectNoDifference(inlineEffects, [.performSystemCommand(windowID: 2, pid: 102, command: .minimize)])

        _ = state.reduce(.windowObserved(second.with { window in window.isMinimized = true }))
        let refreshed = try #require(state.interactionMode[case: \.switcher])
        expectNoDifference(refreshed.selectedCandidate?.isMinimized, true)
        expectNoDifference(state.overlays.panel, .switcher(refreshed))

        let commitEffects = state.reduce(.switcherInteraction(session: session, action: .commit))
        expectNoDifference(state.interactionMode, .idle)
        expectNoDifference(state.focusedWindowID, 2)
        expectNoDifference(state.overlays.panel, nil)
        #expect(commitEffects.contains(.focusWindow(windowID: 2, pid: 102, sameAppHandoff: false)))
    }

    @Test func switcherTabGroupIdentityCannotCollideWithStandaloneWindowIDsOrOtherApps() {
        let windows = [
            DesktopFixtures.makeWindow(id: 1, bundleID: "a", appName: "A", title: "Tab", mruRank: 3).with { window in window.tabGroupID = "3" },
            DesktopFixtures.makeWindow(id: 2, bundleID: "a", appName: "A", title: "Recent Tab", mruRank: 1).with { window in window.tabGroupID = "3" },
            DesktopFixtures.makeWindow(id: 3, bundleID: "a", appName: "A", title: "Standalone", mruRank: 2),
            DesktopFixtures.makeWindow(id: 4, bundleID: "b", appName: "B", title: "Other App Tab", mruRank: 4).with { window in window.tabGroupID = "3" }
        ]
        let profile = SwitcherProfile(slot: 1, title: "Tabs", filter: SwitcherFilter(grouping: .tab))
        let state = SwitcherState(profile, query: "", input: .init(session: 1, focus: .search), displayID: nil, in: DesktopFixtures.makeState(windows: windows, focusedWindowID: 1))
        expectNoDifference(state.items.map(\.id), [.window(2), .window(3), .window(4)])
        expectNoDifference(state.groupCounts, [.window(2): 2, .window(3): 1, .window(4): 1])
        expectNoDifference(state.selectedCandidate?.id, .window(2))
    }

    @Test(arguments: SwitcherProfile.Order.allCases) func anAppWithoutAWindowStandsBehindTheWindows(order: SwitcherProfile.Order) {
        var desktop = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1, appName: "Editor", mruRank: 2), DesktopFixtures.makeWindow(id: 2, appName: "Editor", mruRank: 1)])
        desktop.applications = [SwitcherApplication(pid: 7, name: "Notes", bundleID: "com.example.Notes", isHidden: false)]
        let profile = SwitcherProfile(slot: 1, title: "All", filter: SwitcherFilter(includeWindowlessApps: true), order: order)
        let state = SwitcherState(profile, query: "", input: .init(session: 1, focus: .search), displayID: nil, in: desktop)
        expectNoDifference(state.items.count, 3)
        expectNoDifference(state.items.last?.id, .application(7))
    }

    @Test func groupedSwitcherSearchFindsMatchingNonrepresentativeWindowAfterFiltering() {
        let windows = [
            DesktopFixtures.makeWindow(id: 1, bundleID: "a", appName: "A", title: "Notes", mruRank: 1), DesktopFixtures.makeWindow(id: 2, bundleID: "a", appName: "A", title: "Budget", mruRank: 2),
            DesktopFixtures.makeWindow(id: 3, bundleID: "a", appName: "A", title: "Budget Hidden", mruRank: 0).with { window in window.isHidden = true },
            DesktopFixtures.makeWindow(id: 4, bundleID: "b", appName: "B", title: "Budget", mruRank: 0)
        ]
        let profile = SwitcherProfile(slot: 2, title: "Apps", filter: SwitcherFilter(conditions: [.activeApp, .notHidden], grouping: .app))
        let state = SwitcherState(profile, query: "Budget", input: .init(session: 1, focus: .search), displayID: nil, in: DesktopFixtures.makeState(windows: windows, focusedWindowID: 1))
        expectNoDifference(state.items.map(\.id), [.window(2)])
        expectNoDifference(state.groupCounts, [.window(2): 2])
        expectNoDifference(state.navigating(.next).groupCounts, [.window(2): 2])
    }

    // --- [BACKLOG]

    @Test(.timeLimit(.minutes(1))) func aBusyReaderStillGetsTheEndOfEachDrag() async {
        let drag = { (window: WindowSnapshot.ID, phase: InputTriggerPhase, x: CGFloat) in
            DesktopEvent.input(.dragHover(DragHoverEvent(windowID: window, cursor: CGPoint(x: x, y: 0), phase: phase)))
        }
        let events = [drag(1, .began, 0), drag(1, .changed, 1), drag(1, .ended, 2), drag(2, .began, 3), drag(2, .changed, 4), drag(2, .changed, 5), drag(2, .ended, 6)]
        let (source, continuation) = AsyncStream<DesktopEvent>.makeStream()
        let queued = Deferred<Void, Never>()
        let coalesced = source.coalesced(
            by: { event in
                (event == events.last ? queued : nil)?.resolve()
                return event.coalescingKey
            }, limit: 256)
        events.forEach { event in continuation.yield(event) }
        continuation.finish()
        _ = await queued.outcome()
        let received = await coalesced.reduce(into: []) { received, event in received.append(event) }
        expectNoDifference(received, [events[0], events[2], events[3], events[5], events[6]])
    }

    @Test(arguments: [("Saved", Duration.milliseconds(1_200)), ("Couldn’t switch, The selected target is no longer available.", .milliseconds(3_600))]) func aMessageStaysAsLongAsItTakesToRead(
        message: String, expected: Duration
    ) {
        var policy = DesktopPolicy()
        expectNoDifference(policy.flashDuration(reading: message), expected)
        policy.flashDuration = .zero
        expectNoDifference(policy.flashDuration(reading: message), .zero)
    }

    @Test(arguments: [("Saved", Duration.milliseconds(1_200)), ("Couldn’t switch, The selected target is no longer available.", .milliseconds(3_600))]) func aMessageStaysAsLongAsItTakesToRead(
        message: String, expected: Duration
    ) {
        var policy = DesktopPolicy()
        expectNoDifference(policy.flashDuration(reading: message), expected)
        policy.flashDuration = .zero
        expectNoDifference(policy.flashDuration(reading: message), .zero)
    }

    @Test func theSwitcherCountsTheDesktopsOfADisplayAsMissionControlDoes() {
        let windows = [
            DesktopFixtures.makeWindow(id: 1, spaceID: 412), DesktopFixtures.makeWindow(id: 2, displayID: 2, spaceID: 20),
            DesktopFixtures.makeWindow(id: 3, spaceID: 9).with { window in window.isFullscreen = true }
        ]
        var desktop = DesktopFixtures.makeState(windows: windows)
        desktop.managedSurfaces = [
            ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10), ZoneSurfaceKey(displayUUID: DesktopFixtures.secondaryUUID, spaceID: 20),
            ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 412)
        ]
        let state = SwitcherState(SwitcherProfile(slot: 1, title: "All"), query: "", input: .init(session: 1, focus: .search), displayID: nil, in: desktop)
        expectNoDifference(windows.map { window in state.desktop(of: .window(window)) }, [.ordinal(2), nil, .fullscreen])
    }
}
