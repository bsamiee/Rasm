internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import System
internal import Testing
internal import WindowControl
internal import WindowLayout
internal import WindowServer

// --- [FIXTURES] ------------------------------------------------------------------------

private enum DomainFixtures {
    static let primaryUUID = UUID(uuidString: "aaaaaaaa-aaaa-aaaa-aaaa-aaaaaaaaaaaa") ?? UUID()
    static let secondaryUUID = UUID(uuidString: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb") ?? UUID()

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
        bounds: CGRect(x: 1_920, y: 0, width: 1_600, height: 900),
        uuid: secondaryUUID,
        usableBounds: CGRect(x: 1_920, y: 40, width: 1_600, height: 860),
        diagonalInches: 24,
        scale: 2,
        isMain: false,
    )

    static func makeWindow(
        id: CGWindowID,
        pid: pid_t = 200,
        bundleID: String = "com.example.App",
        appName: String = "App",
        title: String = "Window",
        frame: CGRect = CGRect(x: 100, y: 100, width: 600, height: 500),
        displayID: UInt32 = 1,
        spaceID: UInt64 = 10,
        isSticky: Bool = false,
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
            isSticky: isSticky,
        )
    }

    static func makeState(
        windows: [WindowSnapshot] = [],
        policy: DesktopPolicy = .standard,
    ) -> DesktopState {
        DesktopState(
            displays: [primaryDisplay, secondaryDisplay],
            activeDisplayID: primaryDisplay.id,
            activeSpaceByDisplay: [primaryUUID: 10, secondaryUUID: 20],
            windows: Dictionary(uniqueKeysWithValues: windows.map { window in (window.id, window) }),
            focusedWindowID: windows.first?.id,
            policy: policy,
        )
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite("TilingZoneStashWorkspace")
struct TilingZoneStashWorkspaceTests {
    // --- [TILING_AND_STRIP]

    @Test func bspTilingBalancesFocusesAndWarpsCursorWhenEnabled() {
        let policy = DesktopPolicy(cursorFollowFocus: true)
        var state = DomainFixtures.makeState(
            windows: [
                DomainFixtures.makeWindow(id: 1),
                DomainFixtures.makeWindow(id: 2),
            ],
            policy: policy,
        )

        let modeEffects = WindowControlReducer.reduce(state: &state, event: .setSpaceLayoutMode(spaceID: 10, mode: .bsp))
        #expect(modeEffects.contains { effect in effect.is(\.writeFrames) })
        expectNoDifference(state.windows[1]?.frame.width, 960)
        expectNoDifference(state.windows[2]?.frame.width, 960)

        let focusEffects = WindowControlReducer.reduce(state: &state, event: .execute(command: .tileFocus(direction: .right)))
        expectNoDifference(state.focusedWindowID, 2)
        #expect(focusEffects.contains { effect in effect.is(\.warpCursor) })
        #expect(focusEffects.contains { effect in effect.is(\.presentFocusBorder) })
    }

    @Test func stripModeReconcilesEmitsEdgePeeksAndCyclesVerticalMembers() {
        var state = DomainFixtures.makeState(
            windows: [
                DomainFixtures.makeWindow(id: 1),
                DomainFixtures.makeWindow(id: 2),
                DomainFixtures.makeWindow(id: 3),
            ]
        )

        let stripEffects = WindowControlReducer.reduce(state: &state, event: .setSpaceLayoutMode(spaceID: 10, mode: .strip))
        #expect(stripEffects.contains { effect in effect.is(\.presentStripEdgePeeks) })

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .stripConsume(direction: .left)))
        let upEffects = WindowControlReducer.reduce(state: &state, event: .execute(command: .tileFocus(direction: .up)))
        #expect(upEffects.contains { effect in effect.is(\.focusWindow) })

        let centerEffects = WindowControlReducer.reduce(state: &state, event: .execute(command: .stripCenter))
        #expect(centerEffects.contains { effect in effect.is(\.writeFrames) })

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .stripToggleTabbed))
        expectNoDifference(state.stripWorkspaces[10]?.columns[state.stripWorkspaces[10]?.viewport.activeColumnIndex ?? 0].style, .tabbed)
    }

    @Test func yabaiDropZoneStacksAndSplitsDirectionally() {
        var state = DomainFixtures.makeState(
            windows: [
                DomainFixtures.makeWindow(id: 1),
                DomainFixtures.makeWindow(id: 2),
            ]
        )
        _ = WindowControlReducer.reduce(state: &state, event: .setSpaceLayoutMode(spaceID: 10, mode: .bsp))

        _ = TilingTransitions.applyDropZone(.split(edge: .minX), draggedWindowID: 2, cursor: CGPoint(x: 100, y: 200), state: &state)
        expectNoDifference(state.windows[2]?.frame.minX, 0)
        expectNoDifference(state.windows[1]?.frame.minX, 960)

        _ = TilingTransitions.applyDropZone(.centerStack, draggedWindowID: 2, cursor: CGPoint(x: 1_200, y: 200), state: &state)
        switch state.tilingWorkspaces[10]?.root {
            case .leaf(let members, _, _):
                expectNoDifference(members, [1, 2])
            case .split, .container, nil:
                Issue.record("Expected stacked leaf node")
        }
    }

    @Test func ruleMatcherAppliesOpacityOneShotSpaceAndScratchpadRules() {
        let opacityRuleID = UUID()
        let opacityRule = WindowRule(
            outcome: WindowRuleOutcome(opacity: 0.85, isOneShot: true),
            id: opacityRuleID,
            appBundlePattern: "^com\\.example\\.HUD$",
        )
        let scratchRule = WindowRule(
            outcome: WindowRuleOutcome(spaceIndex: 2, scratchpadName: "term"),
            appBundlePattern: "^com\\.example\\.Term$",
        )
        var state = DomainFixtures.makeState()
        state.rules = RuleMatcher(rules: [opacityRule, scratchRule])

        let firstEffects = WindowControlReducer.reduce(
            state: &state,
            event: .windowObserved(DomainFixtures.makeWindow(id: 10, bundleID: "com.example.HUD")),
        )
        #expect(firstEffects.contains(.setWindowAlpha(windowID: 10, alpha: 0.85)))
        #expect(state.consumedOneShotRuleIDs.contains(opacityRuleID))

        let secondEffects = WindowControlReducer.reduce(
            state: &state,
            event: .windowObserved(DomainFixtures.makeWindow(id: 11, bundleID: "com.example.HUD")),
        )
        #expect(!secondEffects.contains(.setWindowAlpha(windowID: 11, alpha: 0.85)))

        let termEffects = WindowControlReducer.reduce(
            state: &state,
            event: .windowObserved(DomainFixtures.makeWindow(id: 12, bundleID: "com.example.Term")),
        )
        expectNoDifference(state.scratchpads["term"], 12)
        #expect(termEffects.contains { effect in effect.is(\.parkWindow) })

        let showScratchEffects = WindowControlReducer.reduce(state: &state, event: .toggleScratchpad(name: "term"))
        #expect(showScratchEffects.contains { effect in effect.is(\.unparkWindow) })
        expectNoDifference(state.focusedWindowID, 12)

        let hideScratchEffects = WindowControlReducer.reduce(state: &state, event: .toggleScratchpad(name: "term"))
        #expect(hideScratchEffects.contains { effect in effect.is(\.parkWindow) })
        expectNoDifference(state.windows[12]?.isHidden, true)
    }

    @Test func missionControlHidesOverlaysAndRestoresFocusBorderWhenEnded() {
        var state = DomainFixtures.makeState(windows: [DomainFixtures.makeWindow(id: 1)])
        _ = WindowControlReducer.reduce(state: &state, event: .switcherOpen(slot: 1))
        #expect(state.interactionMode.is(\.switcher))

        let enterEffects = WindowControlReducer.reduce(state: &state, event: .windowServer(.missionControlChanged(active: true)))
        expectNoDifference(state.interactionMode, .idle)
        #expect(enterEffects.contains(.hideSwitcher))
        #expect(enterEffects.contains(.hideFocusBorder))
        #expect(enterEffects.contains(.hideStripEdgePeeks))

        let exitEffects = WindowControlReducer.reduce(state: &state, event: .windowServer(.missionControlChanged(active: false)))
        #expect(exitEffects.contains { effect in effect.is(\.presentFocusBorder) })
    }

    @Test func virtualWorkspaceSwitchParksNonStickyWindowsAndUnparksTarget() {
        let regular = DomainFixtures.makeWindow(id: 1, pid: 201)
        let sticky = DomainFixtures.makeWindow(id: 2, pid: 202, isSticky: true)
        let targetWin = DomainFixtures.makeWindow(id: 3, pid: 203)
        var state = DomainFixtures.makeState(windows: [regular, sticky, targetWin])
        state.virtualWorkspaces = [1: [1, 2], 2: [3]]

        let effects = WindowControlReducer.reduce(state: &state, event: .virtualWorkspaceSwitch(slot: 2))
        expectNoDifference(state.activeVirtualWorkspace, 2)
        #expect(
            effects.contains(
                .parkWindow(
                    windowID: 1,
                    pid: 201,
                    originalFrame: regular.frame,
                    displayBounds: DomainFixtures.primaryDisplay.bounds,
                    currentSpaceID: 10,
                )
            )
        )
        #expect(
            !effects.contains(
                .parkWindow(
                    windowID: 2,
                    pid: 202,
                    originalFrame: sticky.frame,
                    displayBounds: DomainFixtures.primaryDisplay.bounds,
                    currentSpaceID: 10,
                )
            )
        )
        #expect(effects.contains(.unparkWindow(windowID: 3, pid: 203, targetSpaceID: 10)))
    }

    // --- [FANCYZONES]

    @Test func fancyZonesQuickHotkeyAppMemoryDisplayChangeOpenOnActiveMonitorAndInZoneTabbing() {
        let surface = ZoneSurfaceKey(displayUUID: DomainFixtures.primaryUUID, spaceID: 10)
        let columnsLayout = ZoneLayout(
            name: "Three Columns",
            kind: .columns(count: 3, spacing: 10),
            quickHotkey: 3,
        )
        let policy = DesktopPolicy(openWindowOnActiveMonitor: true)
        var state = DomainFixtures.makeState(
            windows: [
                DomainFixtures.makeWindow(id: 1, bundleID: "com.example.Browser"),
                DomainFixtures.makeWindow(id: 2, bundleID: "com.example.Docs"),
            ],
            policy: policy,
        )

        let assignEffects = WindowControlReducer.reduce(
            state: &state,
            event: .zoneAssignLayout(layout: columnsLayout, surface: surface),
        )
        #expect(assignEffects.contains { effect in effect.is(\.flashToast) })

        let quickEffects = WindowControlReducer.reduce(
            state: &state,
            event: .zoneQuickSwitch(hotkey: 3, displayID: 1),
        )
        #expect(quickEffects.contains { effect in effect.is(\.flashToast) })

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .zone(index: 0), target: .window(id: 1)))
        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .zone(index: 0), target: .window(id: 2)))

        let tabEffects = WindowControlReducer.reduce(
            state: &state,
            event: .zoneCycleTab(surface: surface, zoneIndex: 0, forward: true),
        )
        expectNoDifference(state.focusedWindowID, 1)
        #expect(tabEffects.contains { effect in effect.is(\.focusWindow) })

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .zone(index: 1), target: .window(id: 2)))
        expectNoDifference(state.zoneTabs[ZoneSlotKey(surface: surface, zoneIndex: 0)]?.windowIDs, [1])
        expectNoDifference(state.zoneTabs[ZoneSlotKey(surface: surface, zoneIndex: 1)]?.windowIDs, [2])

        let offMonitorNewWindow = DomainFixtures.makeWindow(
            id: 4,
            bundleID: "com.example.Fresh",
            frame: CGRect(x: 2_000, y: 100, width: 400, height: 300),
            displayID: 2,
            spaceID: 20,
        )
        _ = WindowControlReducer.reduce(state: &state, event: .windowObserved(offMonitorNewWindow))
        expectNoDifference(state.windows[4]?.displayID, 1)
        expectNoDifference(state.windows[4]?.spaceID, 10)

        let newBrowser = DomainFixtures.makeWindow(id: 3, bundleID: "com.example.Browser", frame: CGRect(x: 50, y: 50, width: 300, height: 300))
        _ = WindowControlReducer.reduce(state: &state, event: .windowObserved(newBrowser))
        expectNoDifference(state.windows[3]?.frame, state.windows[1]?.frame)

        let shrunkDisplay = DisplayFrame(
            id: 1,
            bounds: CGRect(x: 0, y: 0, width: 1_280, height: 800),
            uuid: DomainFixtures.primaryUUID,
            usableBounds: CGRect(x: 0, y: 40, width: 1_280, height: 760),
            isMain: true,
        )
        let repositionEffects = WindowControlReducer.reduce(
            state: &state,
            event: .displaysChanged(
                displays: [shrunkDisplay],
                activeDisplayID: 1,
                spacesByDisplay: [DomainFixtures.primaryUUID: 10],
            ),
        )
        #expect(repositionEffects.contains { effect in effect.is(\.writeFrames) })
        let expectedZone = columnsLayout.combinedZonesRect([0], in: shrunkDisplay.usableBounds)
        expectNoDifference(state.windows[1]?.frame, expectedZone)
    }

    @Test func zoneEditorCommitsUpdatedLayout() {
        let surface = ZoneSurfaceKey(displayUUID: DomainFixtures.primaryUUID, spaceID: 10)
        var state = DomainFixtures.makeState()

        _ = WindowControlReducer.reduce(state: &state, event: .zoneEditBegin(surface: surface))
        #expect(state.interactionMode.is(\.zoneEditing))

        let edited = ZoneLayout(name: "Priority Focus", kind: .priorityGrid(spacing: 12), quickHotkey: 1)
        _ = WindowControlReducer.reduce(state: &state, event: .zoneEditUpdate(layout: edited, selectedIndices: [0, 1]))
        let commitEffects = WindowControlReducer.reduce(state: &state, event: .zoneEditCommit)

        expectNoDifference(state.interactionMode, .idle)
        expectNoDifference(state.zones.layout(for: surface)?.id, edited.id)
        #expect(commitEffects.contains(.hideZoneEditor))
    }

    // --- [STASH]

    @Test func stashDebouncedHoverCancelRevealDragDropCrossSpaceDeferredAndShutdownRestore() {
        let initialFrame = CGRect(x: 300, y: 200, width: 500, height: 400)
        let dragged = DomainFixtures.makeWindow(id: 41, pid: 401, bundleID: "com.example.Finder", frame: CGRect(x: 600, y: 200, width: 400, height: 300))
        var state = DomainFixtures.makeState(
            windows: [
                DomainFixtures.makeWindow(id: 40, pid: 400, bundleID: "com.example.Notes", frame: initialFrame, spaceID: 10),
                dragged,
            ]
        )

        let stashEffects = WindowControlReducer.reduce(state: &state, event: .execute(command: .stash(edge: .minX)))
        let isStashed = state.stash.entries[40] != nil
        #expect(isStashed)
        let stashWrites = stashEffects.compactMap { effect in effect[case: \.writeFrames] }.flatMap(\.self)
        expectNoDifference(stashWrites.first?.lane, .park)

        let hoverSchedule = WindowControlReducer.reduce(
            state: &state,
            event: .stashHover(cursor: CGPoint(x: 4, y: 250), at: .milliseconds(100)),
        )
        expectNoDifference(state.stash.entries[40]?.isRevealed, false)
        expectNoDifference(hoverSchedule, [.scheduleStashReveal(windowID: 40, delay: .milliseconds(80))])

        let throttledEffects = WindowControlReducer.reduce(
            state: &state,
            event: .stashHover(cursor: CGPoint(x: 900, y: 250), at: .milliseconds(105)),
        )
        #expect(throttledEffects.isEmpty)

        let cancelSchedule = WindowControlReducer.reduce(
            state: &state,
            event: .stashHover(cursor: CGPoint(x: 900, y: 250), at: .milliseconds(200)),
        )
        expectNoDifference(cancelSchedule, [.cancelStashReveal(windowID: 40)])

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .stashHover(cursor: CGPoint(x: 4, y: 250), at: .milliseconds(300)),
        )
        let revealEffects = WindowControlReducer.reduce(state: &state, event: .stashRevealDue(windowID: 40))
        expectNoDifference(state.stash.entries[40]?.isRevealed, true)
        #expect(revealEffects.contains { effect in effect.is(\.writeFrames) })

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .stashHover(cursor: CGPoint(x: 900, y: 250), at: .milliseconds(400)),
        )
        expectNoDifference(state.stash.entries[40]?.isRevealed, false)

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .dragUpdated(event: DragHoverEvent(windowID: 41, cursor: CGPoint(x: 600, y: 250), phase: .began), modifiers: []),
        )
        _ = WindowControlReducer.reduce(
            state: &state,
            event: .dragUpdated(event: DragHoverEvent(windowID: 41, cursor: CGPoint(x: 4, y: 250), phase: .changed), modifiers: []),
        )
        expectNoDifference(state.stash.entries[40]?.isRevealed, true)

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .dragUpdated(event: DragHoverEvent(windowID: 41, cursor: CGPoint(x: 800, y: 250), phase: .changed), modifiers: []),
        )
        expectNoDifference(state.stash.entries[40]?.isRevealed, false)

        _ = WindowControlReducer.reduce(
            state: &state,
            event: .dragUpdated(event: DragHoverEvent(windowID: 41, cursor: CGPoint(x: 4, y: 250), phase: .changed), modifiers: []),
        )
        let dropEffects = WindowControlReducer.reduce(
            state: &state,
            event: .dragUpdated(event: DragHoverEvent(windowID: 41, cursor: CGPoint(x: 4, y: 250), phase: .ended), modifiers: []),
        )
        expectNoDifference(state.focusedWindowID, 40)
        #expect(dropEffects.contains { effect in effect.is(\.focusWindow) })

        state.activeSpaceByDisplay[DomainFixtures.primaryUUID] = 99
        let deferredUnstash = WindowControlReducer.reduce(state: &state, event: .execute(command: .unstash(edge: .minX)))
        #expect(deferredUnstash.isEmpty)
        expectNoDifference(state.deferredUnstashFrames[40], initialFrame)

        state.activeSpaceByDisplay[DomainFixtures.primaryUUID] = 10
        let restoredOnSpace = WindowControlReducer.reduce(state: &state, event: .windowServer(.activeSpaceChanged))
        #expect(state.deferredUnstashFrames.isEmpty)
        expectNoDifference(state.windows[40]?.frame, initialFrame)
        #expect(restoredOnSpace.contains(.writeFrames([FrameWriteRequest(windowID: 40, pid: 400, targetFrame: initialFrame, lane: .ordinary)])))

        _ = WindowControlReducer.reduce(state: &state, event: .execute(command: .stash(edge: .minX), target: .window(id: 40)))
        _ = WindowControlReducer.reduce(state: &state, event: .applicationActivated(pid: 400, bundleID: "com.example.Notes"))
        expectNoDifference(state.stash.entries[40]?.isRevealed, true)

        let shutdownEffects = WindowControlReducer.reduce(state: &state, event: .shutdown)
        #expect(state.stash.entries.isEmpty)
        expectNoDifference(state.windows[40]?.frame, initialFrame)
        #expect(shutdownEffects.contains(.writeFrames([FrameWriteRequest(windowID: 40, pid: 400, targetFrame: initialFrame, lane: .closing)])))
    }

    // --- [WORKSPACE_LAYOUTS]

    @Test func workspaceLayoutCapturesArrangesAndLaunchesMissingApps() {
        let runningEditor = DomainFixtures.makeWindow(
            id: 50,
            pid: 500,
            bundleID: "com.example.Editor",
            frame: CGRect(x: 0, y: 40, width: 960, height: 1_040),
        )
        var state = DomainFixtures.makeState(windows: [runningEditor])
        let layoutID = UUID()
        let surface = ZoneSurfaceKey(displayUUID: DomainFixtures.primaryUUID, spaceID: 10)
        let layout = ZoneLayout(name: "Four Columns", kind: .columns(count: 4, spacing: 0))
        _ = WindowControlReducer.reduce(state: &state, event: .zoneAssignLayout(layout: layout, surface: surface))

        let captureEffects = WindowControlReducer.reduce(
            state: &state,
            event: .workspaceLayoutCapture(name: "Coding", id: layoutID),
        )
        expectNoDifference(state.workspaceLayouts[layoutID]?.apps.count, 1)
        expectNoDifference(state.workspaceLayouts[layoutID]?.apps.first?.zoneIndices, [0, 1])
        #expect(captureEffects.contains { effect in effect.is(\.persistWorkspaceLayout) })

        let expanded = WorkspaceLayoutSnapshot(
            name: "Coding",
            apps: [
                WorkspaceAppSnapshot(
                    bundleID: "com.example.Editor",
                    displayUUID: DomainFixtures.primaryUUID,
                    normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1),
                    zoneIndices: [2, 3],
                    launchTarget: .appBundle(bundleID: "com.example.Editor"),
                ),
                WorkspaceAppSnapshot(
                    bundleID: "com.example.Docs",
                    displayUUID: DomainFixtures.secondaryUUID,
                    normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1),
                    launchTarget: .url(urlString: "https://example.com/docs"),
                ),
            ],
            id: layoutID,
            displays: state.displays,
        )
        _ = WindowControlReducer.reduce(state: &state, event: .workspaceLayoutSave(expanded))

        let applyEffects = WindowControlReducer.reduce(state: &state, event: .workspaceLayoutApply(id: layoutID))
        expectNoDifference(state.windows[50]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))
        #expect(applyEffects.contains(.launchTarget(target: .url(urlString: "https://example.com/docs"), bundleID: "com.example.Docs")))
    }

    @Test func fileLayoutPersistencePersistsLoadsAndDeletesAtomically() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appending(component: "wc-layouts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer {
            do {
                try FileManager.default.removeItem(at: tempDir)
            } catch {
                Issue.record(error)
            }
        }
        let store = LayoutPersistence.file(directory: FilePath(tempDir.path(percentEncoded: false)))
        let layout = WorkspaceLayoutSnapshot(
            name: "Studio",
            apps: [
                WorkspaceAppSnapshot(
                    bundleID: "com.example.Studio",
                    displayUUID: DomainFixtures.primaryUUID,
                    normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1),
                )
            ],
        )

        try await store.save(layout)
        let loaded = try await store.loadAll()
        expectNoDifference(loaded, [layout])

        try await store.delete(layout.id)
        let afterDelete = try await store.loadAll()
        expectNoDifference(afterDelete, [])
    }
}
