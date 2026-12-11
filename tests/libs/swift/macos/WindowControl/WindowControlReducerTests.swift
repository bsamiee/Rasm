internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import KeyLayout
internal import Testing
internal import WindowControl
internal import WindowLayout
internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private enum ReducerFixtures {
    static let primaryUUID = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
    static let secondaryUUID = UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID()

    static let primaryDisplay = DisplayFrame(
        id: 1,
        bounds: CGRect(x: 0, y: 0, width: 1_920, height: 1_080),
        uuid: primaryUUID,
        usableBounds: CGRect(x: 0, y: 40, width: 1_920, height: 1_040),
        diagonalInches: 27,
        scale: 2,
        isMain: true,
    )

    static let secondaryDisplay = DisplayFrame(
        id: 2,
        bounds: CGRect(x: 1_920, y: 0, width: 1_440, height: 900),
        uuid: secondaryUUID,
        usableBounds: CGRect(x: 1_920, y: 40, width: 1_440, height: 860),
        diagonalInches: 24,
        scale: 2,
        isMain: false,
    )

    static func makeWindow(
        id: CGWindowID,
        pid: pid_t = 100,
        bundleID: String = "com.example.Editor",
        appName: String = "Editor",
        title: String = "Document",
        frame: CGRect = CGRect(x: 100, y: 100, width: 800, height: 600),
        displayID: UInt32 = 1,
        spaceID: UInt64 = 10,
        opacity: Float = 1,
        mruRank: Int = 1,
    ) -> WindowSnapshot {
        WindowSnapshot(
            id: id,
            pid: pid,
            bundleID: bundleID,
            appName: appName,
            title: title,
            frame: frame,
            displayID: displayID,
            spaceID: spaceID,
            opacity: opacity,
            mruRank: mruRank,
        )
    }

    static func makeState(
        windows: [WindowSnapshot] = [],
        focusedWindowID: CGWindowID? = nil,
        policy: DesktopPolicy = .standard,
    ) -> DesktopState {
        DesktopState(
            displays: [primaryDisplay, secondaryDisplay],
            activeDisplayID: primaryDisplay.id,
            activeSpaceByDisplay: [primaryUUID: 10, secondaryUUID: 20],
            windows: Dictionary(uniqueKeysWithValues: windows.map { window in (window.id, window) }),
            focusedWindowID: focusedWindowID ?? windows.first?.id,
            policy: policy,
        )
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite("WindowControlReducer")
struct WindowControlReducerTests {
    // --- [PLACEMENT_AND_CYCLES]

    @Test func placesWindowInLeftHalfRecordsUndoUpdatesFocusBorderAndRestoresInitial() {
        let initialFrame = CGRect(x: 200, y: 180, width: 700, height: 500)
        var state = ReducerFixtures.makeState(
            windows: [ReducerFixtures.makeWindow(id: 1, frame: initialFrame)]
        )

        let snapEffects = WindowControlReducer.reduce(
            state: &state,
            event: .execute(command: .place(action: .region(rect: WindowPlacement.leftHalf)), target: .focused),
        )
        let expectedLeft = CGRect(x: 0, y: 40, width: 960, height: 1_040)
        expectNoDifference(state.windows[1]?.frame, expectedLeft)
        #expect(snapEffects.contains(.writeFrames([FrameWriteRequest(windowID: 1, pid: 100, targetFrame: expectedLeft, lane: .ordinary)])))
        #expect(snapEffects.contains { effect in effect.is(\.presentFocusBorder) })

        let undoEffects = WindowControlReducer.reduce(state: &state, event: .execute(command: .undo))
        expectNoDifference(state.windows[1]?.frame, initialFrame)
        #expect(undoEffects.contains(.writeFrames([FrameWriteRequest(windowID: 1, pid: 100, targetFrame: initialFrame, lane: .ordinary)])))
        #expect(undoEffects.contains { effect in effect.is(\.presentFocusBorder) })

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .execute(command: .place(action: .region(rect: WindowPlacement.rightHalf))),
        )
        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .initial))
        expectNoDifference(state.windows[1]?.frame, initialFrame)
    }

    @Test func cyclesForwardReversesWithShiftAndRecordsBindingSequenceOrigin() {
        var state = ReducerFixtures.makeState(
            windows: [ReducerFixtures.makeWindow(id: 7)]
        )
        let originID = UUID(uuidString: "55555555-5555-5555-5555-555555555555") ?? UUID()
        let cycle: WindowCommand = .cycle(
            id: "halves",
            steps: [
                .place(action: .region(rect: WindowPlacement.leftHalf)),
                .place(action: .region(rect: WindowPlacement.rightHalf)),
                .place(action: .region(rect: WindowPlacement.maximize)),
            ],
            reverseOnShift: true,
        )
        let shortcut = SystemShortcut(keyCode: 4, modifiers: [.command, .option])
        state.bindings = BindingStore(bindings: [BindingLink(trigger: shortcut, command: cycle, sequenceOriginID: originID)])

        _ = WindowControlReducer.reduce(state: &state, event: .input(.keyChord(shortcut)))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 0, y: 40, width: 960, height: 1_040))
        expectNoDifference(state.cycles.cursors[CycleKey(windowID: 7, cycleID: "halves")]?.sequenceOriginActionID, originID.uuidString)

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: cycle))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: cycle, shiftHeld: true))
        expectNoDifference(state.windows[7]?.frame, CGRect(x: 0, y: 40, width: 960, height: 1_040))
    }

    @Test func fillActionWithEmptyObstaclesAvoidsVisibleSiblingWindows() {
        let obstacle = ReducerFixtures.makeWindow(id: 1, frame: CGRect(x: 0, y: 40, width: 960, height: 1_040))
        let target = ReducerFixtures.makeWindow(id: 2, frame: CGRect(x: 100, y: 100, width: 400, height: 300))
        var state = ReducerFixtures.makeState(windows: [obstacle, target], focusedWindowID: 2)

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .execute(command: .place(action: .fill(avoiding: [])), target: .focused),
        )
        expectNoDifference(state.windows[2]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))
    }

    @Test func minimizeOthersTargetsEveryOtherVisibleWindowOnSameSpace() {
        let focused = ReducerFixtures.makeWindow(id: 1, pid: 101, spaceID: 10)
        let siblingA = ReducerFixtures.makeWindow(id: 2, pid: 102, bundleID: "com.example.B", spaceID: 10, mruRank: 2)
        let siblingB = ReducerFixtures.makeWindow(id: 3, pid: 103, bundleID: "com.example.C", spaceID: 10, mruRank: 3)
        let otherSpace = ReducerFixtures.makeWindow(id: 4, pid: 104, bundleID: "com.example.D", spaceID: 20, mruRank: 4)
        var state = ReducerFixtures.makeState(windows: [focused, siblingA, siblingB, otherSpace], focusedWindowID: 1)

        let effects = WindowControlReducer.reduce(
            state: &state,
            event: .execute(command: .system(command: .minimizeOthers), target: .focused),
        )
        expectNoDifference(
            effects,
            [
                .performSystemCommand(windowID: 2, pid: 102, bundleID: "com.example.B", command: .minimize),
                .performSystemCommand(windowID: 3, pid: 103, bundleID: "com.example.C", command: .minimize),
            ],
        )
    }

    @Test func pairedCommandSelectsOppositeWhenShiftHeld() {
        var state = ReducerFixtures.makeState(windows: [ReducerFixtures.makeWindow(id: 3)])
        let paired: WindowCommand = .paired(
            primary: .place(action: .region(rect: WindowPlacement.leftHalf)),
            opposite: .place(action: .region(rect: WindowPlacement.rightHalf)),
        )

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: paired, shiftHeld: true))
        expectNoDifference(state.windows[3]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))
    }

    @Test func movesWindowToNextDisplayProportionallyAndUpdatesSpaceID() {
        let leftHalf = CGRect(x: 0, y: 40, width: 960, height: 1_040)
        var state = ReducerFixtures.makeState(windows: [ReducerFixtures.makeWindow(id: 5, frame: leftHalf)])

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .display(selector: .next)))
        expectNoDifference(state.windows[5]?.displayID, 2)
        expectNoDifference(state.windows[5]?.spaceID, 20)
        expectNoDifference(state.windows[5]?.frame, CGRect(x: 1_920, y: 40, width: 720, height: 860))
    }

    @Test func cooperativeResizeAdjustsAdjacentSibling() {
        let left = ReducerFixtures.makeWindow(id: 1, frame: CGRect(x: 0, y: 40, width: 960, height: 1_040))
        let right = ReducerFixtures.makeWindow(id: 2, frame: CGRect(x: 960, y: 40, width: 960, height: 1_040))
        var state = ReducerFixtures.makeState(windows: [left, right])

        let effects = WindowControlReducer.reduce(
            state: &state,
            event: .cooperativeResize(windowID: 1, proposedFrame: CGRect(x: 0, y: 40, width: 1_200, height: 1_040)),
        )
        expectNoDifference(state.windows[1]?.frame, CGRect(x: 0, y: 40, width: 1_200, height: 1_040))
        expectNoDifference(state.windows[2]?.frame, CGRect(x: 1_200, y: 40, width: 720, height: 1_040))
        #expect(!effects.isEmpty)

        let upperLeft = ReducerFixtures.makeWindow(id: 1, frame: CGRect(x: 0, y: 40, width: 960, height: 520))
        let upperRight = ReducerFixtures.makeWindow(id: 2, frame: CGRect(x: 960, y: 40, width: 960, height: 520))
        let lowerLeft = ReducerFixtures.makeWindow(id: 3, frame: CGRect(x: 0, y: 560, width: 960, height: 520))
        let lowerRight = ReducerFixtures.makeWindow(id: 4, frame: CGRect(x: 960, y: 560, width: 960, height: 520))
        state = ReducerFixtures.makeState(windows: [upperLeft, upperRight, lowerLeft, lowerRight])
        let edges: DragKind = .resize(edges: [.maxX, .maxY])
        _ = WindowControlReducer.reduce(
            state: &state,
            event: .input(.dragHover(DragHoverEvent(windowID: 1, cursor: CGPoint(x: 960, y: 560), phase: .began, dragKind: edges))),
        )
        _ = WindowControlReducer.reduce(
            state: &state,
            event: .input(.dragHover(DragHoverEvent(windowID: 1, cursor: CGPoint(x: 1_100, y: 650), phase: .changed, dragKind: edges))),
        )
        expectNoDifference(state.windows[1]?.frame, CGRect(x: 0, y: 40, width: 1_100, height: 610))
        expectNoDifference(state.windows[4]?.frame, CGRect(x: 1_100, y: 650, width: 820, height: 430))
        #expect(state.ledger.entries.isEmpty)

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .input(.dragHover(DragHoverEvent(windowID: 1, cursor: CGPoint(x: 1_020, y: 620), phase: .ended, dragKind: edges))),
        )
        expectNoDifference(state.windows[1]?.frame, CGRect(x: 0, y: 40, width: 1_020, height: 580))
        expectNoDifference(state.windows[2]?.frame, CGRect(x: 1_020, y: 40, width: 900, height: 520))
        expectNoDifference(state.windows[3]?.frame, CGRect(x: 0, y: 620, width: 960, height: 460))
        expectNoDifference(state.windows[4]?.frame, CGRect(x: 1_020, y: 620, width: 900, height: 460))
        expectNoDifference(state.ledger.entries[1]?.undoStack, [upperLeft.frame])
        expectNoDifference(state.ledger.entries[4]?.undoStack, [lowerRight.frame])
        expectNoDifference(state.interactionMode, .idle)
    }

    // --- [INTERACTION_MODES]

    @Test func radialMenuLifecycleSupportsLeftClickCycleAdvanceAndConcentricRings() {
        let cycleCommand: WindowCommand = .cycle(
            id: "right-widths",
            steps: [
                .place(action: .region(rect: WindowPlacement.rightHalf)),
                .place(action: .region(rect: WindowPlacement.rightThird)),
                .place(action: .region(rect: WindowPlacement.rightTwoThirds)),
            ],
            reverseOnShift: true,
        )
        var slotCommands = DesktopPolicy.standardRadialSlotCommands
        slotCommands[2] = cycleCommand
        let policy = DesktopPolicy(radialSlotCommands: slotCommands)
        var state = ReducerFixtures.makeState(windows: [ReducerFixtures.makeWindow(id: 11)], policy: policy)
        let origin = CGPoint(x: 600, y: 500)

        let openEffects = WindowControlReducer.reduce(
            state: &state,
            event: .input(.modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, cursorLocation: origin))),
        )
        #expect(state.interactionMode.is(\.radial))
        #expect(openEffects.contains { effect in effect.is(\.presentRadialMenu) })
        #expect(openEffects.contains { effect in effect.is(\.presentZonePreview) })

        let moveEffects = WindowControlReducer.reduce(
            state: &state,
            event: .radialMoved(pointer: CGPoint(x: origin.x + 50, y: origin.y)),
        )
        #expect(moveEffects.contains { effect in effect.is(\.presentZonePreview) })

        let clickAdvanceEffects = WindowControlReducer.reduce(
            state: &state,
            event: .input(.mouseTrigger(MouseTriggerEvent(buttonNumber: 0, phase: .began, location: CGPoint(x: origin.x + 50, y: origin.y)))),
        )
        #expect(clickAdvanceEffects.contains { effect in effect.is(\.presentZonePreview) })

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .radialMoved(pointer: CGPoint(x: origin.x + 90, y: origin.y)),
        )
        let commitEffects = WindowControlReducer.reduce(state: &state, event: .radialCommit)
        expectNoDifference(state.interactionMode, .idle)
        #expect(commitEffects.contains(.hideRadialMenu))
        #expect(commitEffects.contains(.hideZonePreview))
        expectNoDifference(state.windows[11]?.frame.width, 640)
    }

    @Test func dragSessionPreservesRuleOpacityAndSpansMultipleZonesWithShift() {
        let surface = ZoneSurfaceKey(displayUUID: ReducerFixtures.primaryUUID, spaceID: 10)
        let threeCols = ZoneLayout(name: "Three Columns", kind: .columns(count: 3, spacing: 0))
        let policy = DesktopPolicy(dragOpacity: 0.6, makeDraggedWindowTransparent: true, restoreWindowFrameOnDrag: true)
        var state = ReducerFixtures.makeState(
            windows: [ReducerFixtures.makeWindow(id: 15, frame: CGRect(x: 0, y: 40, width: 960, height: 1_040), opacity: 0.85)],
            policy: policy,
        )
        state.ledger = state.ledger.recording(
            CGRect(x: 0, y: 40, width: 960, height: 1_040),
            previousFrame: CGRect(x: 100, y: 120, width: 600, height: 500),
            for: 15,
            in: ReducerFixtures.primaryDisplay,
        )
        state.zones = state.zones.registering(threeCols).assigning(threeCols.id, to: surface)

        let beginEffects = WindowControlReducer.reduce(
            state: &state,
            event: .input(
                .dragHover(
                    DragHoverEvent(windowID: 15, cursor: CGPoint(x: 200, y: 300), phase: .began, modifiers: [.shift])
                )
            ),
        )
        #expect(state.interactionMode.is(\.dragging))
        #expect(beginEffects.contains(.setWindowAlpha(windowID: 15, alpha: 0.6)))
        expectNoDifference(state.windows[15]?.frame.size, CGSize(width: 600, height: 500))

        let spanEffects = WindowControlReducer.reduce(
            state: &state,
            event: .input(
                .dragHover(
                    DragHoverEvent(windowID: 15, cursor: CGPoint(x: 960, y: 300), phase: .changed, modifiers: [.shift])
                )
            ),
        )
        #expect(spanEffects.contains { effect in effect.is(\.presentZonePreview) })

        let endEffects = WindowControlReducer.reduce(
            state: &state,
            event: .input(
                .dragHover(
                    DragHoverEvent(windowID: 15, cursor: CGPoint(x: 960, y: 300), phase: .ended, modifiers: [.shift])
                )
            ),
        )
        expectNoDifference(state.interactionMode, .idle)
        #expect(endEffects.contains(.setWindowAlpha(windowID: 15, alpha: 0.85)))
        #expect(endEffects.contains(.hideZonePreview))
        expectNoDifference(state.windows[15]?.frame, CGRect(x: 0, y: 40, width: 1_280, height: 1_040))
    }

    @Test func switcherSwitchesProfilesWithoutFlickerFiltersPerformsInlineActionAndFocuses() throws {
        let first = ReducerFixtures.makeWindow(id: 1, pid: 101, bundleID: "com.example.Alpha", appName: "Alpha", title: "Notes", mruRank: 1)
        let second = ReducerFixtures.makeWindow(id: 2, pid: 102, bundleID: "com.example.Beta", appName: "Beta", title: "Terminal", mruRank: 2)
        var state = ReducerFixtures.makeState(windows: [first, second], focusedWindowID: 1)

        _ = WindowControlReducer.reduce(state: &state, event: .switcherOpen(slot: 1))
        #expect(state.interactionMode.is(\.switcher))

        let switchProfileEffects = WindowControlReducer.reduce(state: &state, event: .switcherOpen(slot: 2))
        #expect(!switchProfileEffects.contains(.hideSwitcher))
        #expect(switchProfileEffects.contains { effect in effect.is(\.presentSwitcher) })

        _ = WindowControlReducer.reduce(state: &state, event: .switcherOpen(slot: 1))
        _ = WindowControlReducer.reduce(state: &state, event: .switcherQueryChanged("Term"))
        let current = try #require(state.interactionMode[case: \.switcher])
        expectNoDifference(current.items.map(\.id), [2])

        let inlineEffects = WindowControlReducer.reduce(
            state: &state,
            event: .execute(command: .switcherAction(action: .toggleMinimize)),
        )
        expectNoDifference(
            inlineEffects,
            [.performSystemCommand(windowID: 2, pid: 102, bundleID: "com.example.Beta", command: .minimize)],
        )

        let observedEffects = WindowControlReducer.reduce(
            state: &state,
            event: .windowObserved(second.with { window in window.isMinimized = true }),
        )
        let refreshed = try #require(state.interactionMode[case: \.switcher])
        expectNoDifference(refreshed.selectedCandidate?.isMinimized, true)
        #expect(observedEffects.contains(.presentSwitcher(refreshed)))

        let commitEffects = WindowControlReducer.reduce(state: &state, event: .switcherCommit)
        expectNoDifference(state.interactionMode, .idle)
        expectNoDifference(state.focusedWindowID, 2)
        #expect(commitEffects.contains(.hideSwitcher))
        #expect(commitEffects.contains(.focusWindow(windowID: 2, pid: 102, sameAppHandoff: false)))
    }

    @Test func interactionModesEnforceMutualExclusionAcrossAllFiveModes() {
        var state = ReducerFixtures.makeState(windows: [ReducerFixtures.makeWindow(id: 21)])
        let surface = ZoneSurfaceKey(displayUUID: ReducerFixtures.primaryUUID, spaceID: 10)

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .input(.modifierTrigger(ModifierTriggerEvent(modifier: .function, phase: .began, cursorLocation: CGPoint(x: 500, y: 500)))),
        )
        #expect(state.interactionMode.is(\.radial))

        let toSwitcher = WindowControlReducer.reduce(state: &state, event: .switcherOpen(slot: 1))
        #expect(state.interactionMode.is(\.switcher))
        #expect(toSwitcher.contains(.hideRadialMenu))

        let toEditor = WindowControlReducer.reduce(state: &state, event: .zoneEditBegin(surface: surface))
        #expect(state.interactionMode.is(\.zoneEditing))
        #expect(toEditor.contains(.hideSwitcher))

        let securePause = WindowControlReducer.reduce(state: &state, event: .input(.secureInputChanged(enabled: true)))
        expectNoDifference(state.interactionMode, .idle)
        #expect(securePause.contains(.hideZoneEditor))
    }
}
