internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import OrderedCollections
internal import Pointer
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct TilingZoneStashWorkspaceTests {

    // --- [TILING]

    @Test func bspTilingBalancesFocusesAndWarpsCursorWhenEnabled() throws {
        var policy = DesktopPolicy.standard
        policy.cursorFollowFocus = true
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1), DesktopFixtures.makeWindow(id: 2)], policy: policy)

        let modeEffects = state.reduce(.execute(command: .workspace(action: .setLayoutMode(on: .space(id: 10), mode: .bsp))))
        let workspace = try #require(state.workspaceKey(for: 10))
        expectNoDifference(modeEffects.written, state.projection(for: workspace)?.frames)
        expectNoDifference(state.projection(for: workspace)?.frames[1]?.width, 960)
        expectNoDifference(state.projection(for: workspace)?.frames[2]?.width, 960)

        let focusEffects = state.reduce(.execute(command: .tileFocus(direction: .right)))
        expectNoDifference(state.focusedWindowID, 2)
        expectNoDifference(
            focusEffects.compactMap { effect in effect[case: \.warpCursor] }, [state.windows[2]?.frame].compactMap { frame in frame.map { frame in CGPoint(x: frame.midX, y: frame.midY) } })
        expectNoDifference(state.overlays.border?.id, 2)
    }

    @Test func stripModeReconcilesEmitsEdgePeeksAndCyclesVerticalMembers() throws {
        let windows = [DesktopFixtures.makeWindow(id: 1), DesktopFixtures.makeWindow(id: 2), DesktopFixtures.makeWindow(id: 3)]
        var state = DesktopFixtures.makeState(windows: windows, focusedWindowID: windows.last?.id)

        _ = state.reduce(.execute(command: .workspace(action: .setLayoutMode(on: .space(id: 10), mode: .strip))))
        expectNoDifference(state.overlays.navigation[DesktopFixtures.primaryUUID]?.workspace, state.workspaceKey(for: 10))

        expectNoDifference(state.workspaceKey(for: 10).flatMap { key in state.layoutWorkspaces[key] }?.strip.activeMember, windows.last?.id)
        _ = state.reduce(.execute(command: .stripConsume(direction: .left)))
        expectNoDifference(state.focusedWindowID, 2)
        let upEffects = state.reduce(.execute(command: .tileFocus(direction: .up)))
        #expect(upEffects.contains { effect in effect[case: \.focusWindow]?.windowID == windows.last?.id })

        _ = state.reduce(.execute(command: .stripCenter))
        let centered = try #require(state.workspaceKey(for: 10))
        let motion = try #require(state.layoutWorkspaces[centered]?.stripMotion)
        expectNoDifference(state.timers, [.stripMotion(centered, revision: motion.revision)])
        var ended = state
        _ = ended.reduce(.shutdown)
        expectNoDifference(ended.timers, [])

        _ = state.reduce(.execute(command: .stripToggleTabbed))
        let strip = state.workspaceKey(for: 10).flatMap { key in state.layoutWorkspaces[key] }?.strip
        expectNoDifference(strip.map { strip in strip.columns[strip.viewport.activeColumnIndex].style }, .tabbed)
    }

    @Test func centerDropStacksAndEdgesSplitTheTarget() throws {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1), DesktopFixtures.makeWindow(id: 2)])
        _ = state.reduce(.execute(command: .workspace(action: .setLayoutMode(on: .space(id: 10), mode: .bsp))))

        let firstBounds = try #require(state.windows[1]?.frame)
        let target = WindowRecord(id: 1, ownerPID: 100, bounds: firstBounds)
        let split = try #require(state.tileDrop(DragDropTarget(target, at: CGPoint(x: firstBounds.minX, y: firstBounds.midY), using: .default), dragging: 2))
        _ = state.drop(split)
        expectNoDifference(state.projection(for: split.workspace)?.frames[2]?.minX, 0)
        expectNoDifference(state.projection(for: split.workspace)?.frames[1]?.minX, 960)

        let shiftedBounds = try #require(state.windows[1]?.frame)
        let shifted = WindowRecord(id: 1, ownerPID: 100, bounds: shiftedBounds)
        let center = DragDropTarget(shifted, at: CGPoint(x: shiftedBounds.midX, y: shiftedBounds.midY), using: DragMonitorPolicy(stackAtCenter: true))
        let stack = try #require(state.tileDrop(center, dragging: 2))
        _ = state.drop(stack)
        switch state.workspaceKey(for: 10).flatMap({ key in state.layoutWorkspaces[key] })?.tiling.root {
        case .stack(let stack): expectNoDifference(stack.members, [1, 2])
        case .container, nil: Issue.record("Expected stacked leaf node")
        }
    }

    @Test func aDropIsPlannedAgainOnceTheLayoutChangedUnderAStillPointer() throws {
        var state = DesktopFixtures.makeState(windows: (1...3).map { id in DesktopFixtures.makeWindow(id: id) })
        _ = state.reduce(.execute(command: .workspace(action: .setLayoutMode(on: .space(id: 10), mode: .bsp))))
        let bounds = try #require(state.windows[1]?.frame)
        let guide = DragDropTarget(WindowRecord(id: 1, ownerPID: 100, bounds: bounds), at: CGPoint(x: bounds.minX, y: bounds.midY), using: .default)
        let hover = { (phase: InputTriggerPhase) in DesktopEvent.input(.dragHover(DragHoverEvent(windowID: 2, cursor: CGPoint(x: bounds.minX, y: bounds.midY), phase: phase, dropTarget: guide))) }
        _ = [.began, .changed].map { phase in state.reduce(hover(phase)) }
        let key = try #require(state.workspaceKey(for: 10))
        let planned = try #require(state.interactionMode[case: \.dragging]?.target?.tile?.0)
        expectNoDifference(planned.previous, state.layoutWorkspaces[key]?.layout)

        state.layoutWorkspaces[key] = state.layoutWorkspaces[key].map { workspace in
            var next = workspace
            next.tiling = workspace.tiling.settingState(.floating, for: 3)
            return next
        }
        _ = state.reduce(hover(.changed))
        let replanned = try #require(state.interactionMode[case: \.dragging]?.target?.tile?.0)
        #expect(replanned.previous != planned.previous)
        expectNoDifference(replanned.previous, state.layoutWorkspaces[key]?.layout)
    }

    // --- [VISIBILITY]

    @Test func rulesApplyOpacityOnceAndParkScratchpadsInTheirWorkspace() {
        let opacityRuleID = UUID()
        let opacityRule = WindowRule(outcome: WindowRuleOutcome(opacity: 0.85, isOneShot: true), id: opacityRuleID, appBundlePattern: RulePattern(rawValue: "^com\\.example\\.HUD$"))
        let scratchRule = WindowRule(outcome: WindowRuleOutcome(workspaceSlot: 2, scratchpadName: "term"), appBundlePattern: RulePattern(rawValue: "^com\\.example\\.Term$"))
        var state = DesktopFixtures.makeState()
        state.rules = RuleMatcher(rules: [opacityRule, scratchRule])

        let firstEffects = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 10, bundleID: "com.example.HUD")))
        #expect(firstEffects.contains(.setWindowAlpha(windowID: 10, alpha: 0.85)))
        #expect(state.consumedOneShotRuleIDs.contains(opacityRuleID))

        let secondEffects = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 11, bundleID: "com.example.HUD")))
        #expect(!secondEffects.contains(.setWindowAlpha(windowID: 11, alpha: 0.85)))

        let termEffects = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 12, bundleID: "com.example.Term")))
        expectNoDifference(state.scratchpads["term"], 12)
        expectNoDifference(state.windowMembership[12]?.slot, 2)
        expectNoDifference(termEffects.compactMap { effect in effect[case: \.parkWindow]?.windowID }, [12])

        let showScratchEffects = state.reduce(.execute(command: .workspace(action: .toggleScratchpad(name: "term"))))
        expectNoDifference(showScratchEffects.compactMap { effect in effect[case: \.unparkWindow]?.windowID }, [12])
        expectNoDifference(state.focusedWindowID, 12)

        let hideScratchEffects = state.reduce(.execute(command: .workspace(action: .toggleScratchpad(name: "term"))))
        expectNoDifference(hideScratchEffects.compactMap { effect in effect[case: \.parkWindow]?.windowID }, [12])
        expectNoDifference(state.windows[12]?.isHidden, true)
    }

    @Test func missionControlHidesOverlaysAndRestoresFocusBorderWhenEnded() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1)])
        _ = state.reduce(.execute(command: .switcherOpen(slot: 1)))
        #expect(state.interactionMode.is(\.switcher))

        _ = state.reduce(.windowServer(.missionControlChanged(active: true)))
        expectNoDifference(state.interactionMode, .idle)

        _ = state.reduce(.windowServer(.missionControlChanged(active: false)))
        expectNoDifference(state.overlays, DesktopOverlays(border: state.windows[1]))
    }

    @Test func virtualWorkspaceSwitchParksNonStickyWindowsAndUnparksTarget() throws {
        let regular = DesktopFixtures.makeWindow(id: 1, pid: 201)
        let sticky = DesktopFixtures.makeWindow(id: 2, pid: 202, isSticky: true)
        let targetWin = DesktopFixtures.makeWindow(id: 3, pid: 203)
        var state = DesktopFixtures.makeState(windows: [regular, sticky, targetWin])
        let source = try #require(state.workspaceKey(for: 10, slot: 1))
        let destination = try #require(state.workspaceKey(for: 10, slot: 2))
        state.windowMembership = [1: source, 2: source, 3: destination]
        state.layoutParkedWindows = [3]

        let effects = state.reduce(.execute(command: .workspace(action: .switchTo(slot: 2))))
        expectNoDifference(state.activeWorkspace?.slot, 2)
        #expect(effects.contains(.parkWindow(windowID: 1, displayBounds: DesktopFixtures.primaryDisplay.bounds)))
        #expect(!effects.contains(.parkWindow(windowID: 2, displayBounds: DesktopFixtures.primaryDisplay.bounds)))
        #expect(effects.contains(.unparkWindow(windowID: 3, targetSpaceID: 10)))
    }

    @Test func theOthersFillThePlaceOfAStashedWindowAndGiveItBack() {
        let bounds = DesktopFixtures.primaryDisplay.usableBounds
        var state = DesktopFixtures.makeState()
        _ = state.reduce(.windowsObserved([1, 2].map { id in DesktopFixtures.makeWindow(id: id) }))
        _ = state.reduce(.execute(command: .workspace(action: .setLayoutMode(mode: .bsp))))
        let halves = state.windows.mapValues(\.frame)

        _ = state.reduce(.execute(command: .stash(edge: .left), target: .window(id: 1)))
        expectNoDifference(state.windows[2]?.frame, bounds)

        let unstashed = state.reduce(.execute(command: .unstash(edge: .left)))
        expectNoDifference(state.windows.mapValues(\.frame), halves)
        let written = unstashed.compactMap { effect in effect[case: \.writeFrames] }.flatMap(\.self).map(\.windowID)
        expectNoDifference(written.sorted(), [1, 2])
    }

    @Test func stashDebouncedHoverCancelRevealDragDropCrossSpaceDeferredAndShutdownRestore() {
        let initialFrame = CGRect(x: 300, y: 200, width: 500, height: 400)
        let dragged = DesktopFixtures.makeWindow(id: 41, pid: 401, bundleID: "com.example.Finder", frame: CGRect(x: 600, y: 200, width: 400, height: 300))
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 40, pid: 400, bundleID: "com.example.Notes", frame: initialFrame, spaceID: 10), dragged])

        let stashEffects = state.reduce(.execute(command: .stash(edge: .left)))
        #expect(state.stash[id: 40] != nil)
        let stashWrites = stashEffects.compactMap { effect in effect[case: \.writeFrames] }.flatMap(\.self)
        expectNoDifference(stashWrites.first?.animates, false)

        let hoverSchedule = state.reduce(.input(.pointerMoved(location: CGPoint(x: 4, y: 250), timestamp: .milliseconds(100))))
        expectNoDifference(state.stash[id: 40]?.isRevealed, false)
        expectNoDifference(hoverSchedule, [])
        expectNoDifference(state.timers, [.stashReveal(40)])

        let throttledEffects = state.reduce(.input(.pointerMoved(location: CGPoint(x: 900, y: 250), timestamp: .milliseconds(105))))
        #expect(throttledEffects.isEmpty)

        let cancelSchedule = state.reduce(.input(.pointerMoved(location: CGPoint(x: 900, y: 250), timestamp: .milliseconds(200))))
        expectNoDifference(cancelSchedule, [])
        expectNoDifference(state.timers, [])

        _ = state.reduce(.input(.pointerMoved(location: CGPoint(x: 4, y: 250), timestamp: .milliseconds(300))))
        let revealEffects = state.reduce(.stashRevealDue(windowID: 40))
        expectNoDifference(state.stash[id: 40]?.isRevealed, true)
        expectNoDifference(Array(revealEffects.written.keys), [40])
        #expect(revealEffects.written[40].map(DesktopFixtures.primaryDisplay.usableBounds.contains) == true)

        _ = state.reduce(.input(.pointerMoved(location: CGPoint(x: 900, y: 250), timestamp: .milliseconds(400))))
        expectNoDifference(state.stash[id: 40]?.isRevealed, false)

        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 41, cursor: CGPoint(x: 600, y: 250), phase: .began))))
        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 41, cursor: CGPoint(x: 4, y: 250), phase: .changed))))
        expectNoDifference(state.stash[id: 40]?.isRevealed, true)

        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 41, cursor: CGPoint(x: 800, y: 250), phase: .changed))))
        expectNoDifference(state.stash[id: 40]?.isRevealed, false)

        _ = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 41, cursor: CGPoint(x: 4, y: 250), phase: .changed))))
        let dropEffects = state.reduce(.input(.dragHover(DragHoverEvent(windowID: 41, cursor: CGPoint(x: 4, y: 250), phase: .ended))))
        expectNoDifference(state.focusedWindowID, 40)
        expectNoDifference(dropEffects.focused, [40])

        state.activeSpaceByDisplay[DesktopFixtures.primaryUUID] = 99
        let deferredUnstash = state.reduce(.execute(command: .unstash(edge: .left)))
        #expect(deferredUnstash.isEmpty)
        expectNoDifference(state.deferredUnstashFrames[40], initialFrame)

        state.activeSpaceByDisplay[DesktopFixtures.primaryUUID] = 10
        let restoredOnSpace = state.reduce(.windowServer(.activeSpaceChanged))
        #expect(state.deferredUnstashFrames.isEmpty)
        expectNoDifference(state.windows[40]?.frame, initialFrame)
        #expect(restoredOnSpace.contains(.writeFrames([FrameWriteRequest(windowID: 40, pid: 400, targetFrame: initialFrame)])))

        _ = state.reduce(.execute(command: .stash(edge: .left), target: .window(id: 40)))
        _ = state.reduce(.windowServer(.frontmostApplicationChanged(pid: 400)))
        expectNoDifference(state.stash[id: 40]?.isRevealed, true)

        let shutdownEffects = state.reduce(.shutdown)
        #expect(state.stash.isEmpty)
        expectNoDifference(state.windows[40]?.frame, initialFrame)
        #expect(shutdownEffects.contains(.writeFrames([FrameWriteRequest(windowID: 40, pid: 400, targetFrame: initialFrame, animates: false)])))
    }

    // --- [ZONES]

    @Test func fancyZonesQuickHotkeyAppMemoryDisplayChangeOpenOnActiveMonitorAndInZoneTabbing() {
        let surface = ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10)
        let columnsLayout = ZoneLayout(name: "Three Columns", kind: .columns(count: 3), spacing: 10, quickHotkey: 3)
        var policy = DesktopPolicy.standard
        policy.openWindowOnActiveMonitor = true
        var state = DesktopFixtures.makeState(
            windows: [DesktopFixtures.makeWindow(id: 1, bundleID: "com.example.Browser"), DesktopFixtures.makeWindow(id: 2, bundleID: "com.example.Docs")], policy: policy)

        let assignEffects = state.reduce(.execute(command: .zones(action: .assign(layout: columnsLayout, surface: surface))))
        expectNoDifference(assignEffects.toasts, ["Three Columns"])

        let quickEffects = state.reduce(.execute(command: .zones(action: .quickSwitch(hotkey: 3, displayID: 1))))
        expectNoDifference(quickEffects.toasts, ["Three Columns"])

        _ = state.reduce(.execute(command: .zone(index: 0), target: .window(id: 1)))
        _ = state.reduce(.execute(command: .zone(index: 0), target: .window(id: 2)))

        let tabEffects = state.reduce(.execute(command: .zones(action: .cycleTab(surface: surface, zoneIndex: 0, reverse: false))))
        expectNoDifference(state.focusedWindowID, 1)
        expectNoDifference(tabEffects.focused, [1])

        _ = state.reduce(.execute(command: .zone(index: 1), target: .window(id: 2)))
        expectNoDifference(state.zoneTabs[ZoneSlotKey(surface: surface, zoneIndex: 0)]?.windowIDs, [1])
        expectNoDifference(state.zoneTabs[ZoneSlotKey(surface: surface, zoneIndex: 1)]?.windowIDs, [2])

        let offMonitorNewWindow = DesktopFixtures.makeWindow(id: 4, bundleID: "com.example.Fresh", frame: CGRect(x: 2_000, y: 100, width: 400, height: 300), displayID: 2, spaceID: 20)
        _ = state.reduce(.windowObserved(offMonitorNewWindow))
        expectNoDifference(state.windows[4]?.displayID, 1)
        expectNoDifference(state.windows[4]?.spaceID, 10)

        let newBrowser = DesktopFixtures.makeWindow(id: 3, bundleID: "com.example.Browser", frame: CGRect(x: 50, y: 50, width: 300, height: 300))
        _ = state.reduce(.windowObserved(newBrowser))
        expectNoDifference(state.windows[3]?.frame, state.windows[1]?.frame)

        let shrunkDisplay = Display(
            configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1_280, height: 800), uuid: DesktopFixtures.primaryUUID, isMain: true),
            usableBounds: CGRect(x: 0, y: 40, width: 1_280, height: 760))
        let repositionEffects = state.reduce(.displaysChanged(displays: [shrunkDisplay], activeDisplayID: 1, spacesByDisplay: [DesktopFixtures.primaryUUID: 10]))
        let expectedZone = columnsLayout.combinedZonesRect([0], in: shrunkDisplay.usableBounds)
        expectNoDifference(repositionEffects.written[1], expectedZone)
        expectNoDifference(state.windows[1]?.frame, expectedZone)
    }

    @Test func zoneEditorCommitsUpdatedLayout() {
        let surface = ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10)
        var state = DesktopFixtures.makeState()

        _ = state.reduce(.execute(command: .zones(action: .edit(surface: surface))))
        expectNoDifference(state.overlays.panel?.zoneEditor?.surface, surface)

        let edited = ZoneLayout(name: "Priority Focus", kind: .priorityGrid(count: 3), spacing: 12, quickHotkey: 1)
        _ = state.reduce(.execute(command: .zones(action: .assign(layout: edited, surface: surface))))

        expectNoDifference(state.interactionMode, .idle)
        expectNoDifference(state.zones.layout(for: surface)?.id, edited.id)
    }

    // --- [WORKSPACE_LAYOUTS]

    @Test func workspaceLayoutCapturesArrangesAndLaunchesMissingApps() throws {
        let documentation = try #require(URL(string: "https://example.com/docs"))
        let runningEditor = DesktopFixtures.makeWindow(id: 50, pid: 500, bundleID: "com.example.Editor", frame: CGRect(x: 0, y: 40, width: 960, height: 1_040))
        var state = DesktopFixtures.makeState(windows: [runningEditor])
        let layoutID = WorkspaceLayoutSnapshot.ID(UUID())
        let surface = ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10)
        let layout = ZoneLayout(name: "Four Columns", kind: .columns(count: 4), spacing: 0)
        _ = state.reduce(.execute(command: .zones(action: .assign(layout: layout, surface: surface))))

        let captureEffects = state.reduce(.execute(command: .workspace(action: .capture(name: "Coding", id: layoutID))))
        expectNoDifference(state.workspaceLayouts[layoutID]?.apps.count, 1)
        expectNoDifference(state.workspaceLayouts[layoutID]?.apps.first?.zoneIndices, [0, 1])
        expectNoDifference(captureEffects.compactMap { effect in effect[case: \.persistWorkspaceLayout] }, [state.workspaceLayouts[layoutID]].compactMap(\.self))

        let expanded = WorkspaceLayoutSnapshot(
            id: layoutID, name: "Coding", displays: state.displays,
            apps: [
                WorkspaceAppSnapshot(
                    bundleID: "com.example.Editor", displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1), zoneIndices: [2, 3],
                    launchTarget: .appBundle(bundleID: "com.example.Editor")),
                WorkspaceAppSnapshot(
                    bundleID: "com.example.Docs", displayUUID: DesktopFixtures.secondaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1), zoneIndices: [],
                    launchTarget: .url(url: documentation))
            ])
        _ = state.reduce(.execute(command: .workspace(action: .save(layout: expanded))))

        let applyEffects = state.reduce(.execute(command: .workspace(action: .apply(id: layoutID))))
        expectNoDifference(state.windows[50]?.frame, CGRect(x: 960, y: 40, width: 960, height: 1_040))
        #expect(applyEffects.contains(.launchTarget(target: .url(url: documentation), bundleID: "com.example.Docs")))
    }

    @Test(.temporaryFolder) func fileLayoutPersistencePersistsLoadsAndDeletesAtomically() async throws {
        let tempDir = try TemporaryFolder.current.url
        let store = LayoutPersistence.file(directory: FilePath(tempDir.path(percentEncoded: false)))
        let layout = WorkspaceLayoutSnapshot(
            id: WorkspaceLayoutSnapshot.ID(UUID()), name: "Studio", displays: [],
            apps: [
                WorkspaceAppSnapshot(
                    bundleID: "com.example.Studio", displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 1), zoneIndices: [], launchTarget: nil)
            ])

        try await store.save(layout)
        let loaded = try await store.loadAll()
        expectNoDifference(loaded, [layout])

        try await store.delete(layout.id)
        let afterDelete = try await store.loadAll()
        expectNoDifference(afterDelete, [])
    }

    @Test(.temporaryFolder) func aSavedLayoutFollowsADocumentThatWasRenamed() async throws {
        let folder = try TemporaryFolder.current.url
        let (draft, final) = (folder.appending(component: "draft.txt"), folder.appending(component: "final.txt"))
        try Data("text".utf8).write(to: draft)
        let store = LayoutPersistence.file(directory: FilePath(folder.appending(component: "layouts").path(percentEncoded: false)))
        let app = WorkspaceAppSnapshot(
            bundleID: "com.example.Editor", displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1), launchTarget: .file(url: draft), documentURL: draft)
        let layout = WorkspaceLayoutSnapshot(id: WorkspaceLayoutSnapshot.ID(UUID()), name: "Draft", displays: [], apps: [app])
        try await store.save(layout)
        let unmoved = await store.located(layout)
        expectNoDifference(unmoved, layout)

        try FileManager.default.moveItem(at: draft, to: final)
        let expected = final.resolvingSymlinksInPath()
        let (located, loaded) = (await store.located(layout), try await store.loadAll())
        let documents = [located, loaded.first].compactMap { layout in layout?.apps.first?.documentURL }
        expectNoDifference(documents.map { url in url.resolvingSymlinksInPath() }, [expected, expected])
        let target = try #require(located.apps.first?.launchTarget)
        expectNoDifference(target, .file(url: try #require(documents.first)))
    }
}
