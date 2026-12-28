internal import CasePaths
internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Pointer
internal import System
internal import Tagged
internal import TestSupport
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

private let screen = CGRect(x: 0, y: 40, width: 1_920, height: 1_040)
private let leftHalf = CGRect(x: 0, y: 40, width: 960, height: 1_040)
private let rightHalf = CGRect(x: 960, y: 40, width: 960, height: 1_040)
private let topHalf = CGRect(x: 0, y: 40, width: 1_920, height: 520)
private let bottomHalf = CGRect(x: 0, y: 560, width: 1_920, height: 520)
private let topLeft = CGRect(x: 0, y: 40, width: 960, height: 520)
private let home = CGRect(x: 300, y: 200, width: 500, height: 400)
private let revealed = CGRect(x: 0, y: 200, width: 500, height: 400)
private let surface = ZoneSurfaceKey(displayUUID: DesktopFixtures.primaryUUID, spaceID: 10)

extension DesktopState {
    fileprivate var shown: [WindowSnapshot.ID: CGRect] { Dictionary(uniqueKeysWithValues: projectedWindows().map { window in (window.id, window.frame) }) }

    @discardableResult fileprivate mutating func run(_ command: WindowCommand, on target: WindowTarget = .focused) -> [DesktopEffect] { reduce(.execute(command: command, target: target)) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TilingZoneStashWorkspaceTests {

    // --- [TILING]

    private func tiled(_ ids: [WindowSnapshot.ID], as mode: LayoutMode, policy: DesktopPolicy = .standard) -> DesktopState {
        var state = DesktopFixtures.makeState(windows: ids.map { id in DesktopFixtures.makeWindow(id: id) }, policy: policy)
        state.run(.workspace(.setLayoutMode(mode: mode)))
        return state
    }

    @Test func aWindowTakesHalfOfTheLastTileAcrossItsLongerSide() {
        let quarter = CGRect(x: 960, y: 40, width: 960, height: 520)
        expectNoDifference(tiled([1, 2, 3], as: .bsp).shown, [1: leftHalf, 2: quarter, 3: quarter.offsetBy(dx: 0, dy: 520)])
    }

    @Test(arguments: [LayoutMode.bsp, .dwindle, .containers]) func windowsThatAreOpenAreTiledAsIfTheyHadOpenedInTurn(mode: LayoutMode) {
        let ids: [WindowSnapshot.ID] = [1, 2, 3, 4, 5]
        var state = tiled([], as: mode)
        ids.forEach { id in _ = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: id))) }
        expectNoDifference(tiled(ids, as: mode).shown, state.shown)
    }

    @Test(arguments: [(2, .left, 1), (2, .down, 3), (3, .up, 2), (1, .left, 1)] as [(WindowSnapshot.ID, Direction, WindowSnapshot.ID)]) func anArrowFocusesTheTileThatWay(
        start: WindowSnapshot.ID, direction: Direction, expected: WindowSnapshot.ID
    ) {
        var state = tiled([1, 2, 3], as: .bsp)
        _ = state.reduce(.focusObserved(start))
        state.run(.tile(.focus(direction: direction)))
        expectNoDifference(state.focusedWindowID, expected)
    }

    @Test(arguments: [(true, [CGPoint(x: 1_440, y: 560)]), (false, [])] as [(Bool, [CGPoint])]) func thePointerGoesToTheMiddleOfTheFocusedWindowWhereAsked(follows: Bool, pointer: [CGPoint]) {
        var policy = DesktopPolicy.standard
        policy.cursorFollowFocus = follows
        var state = tiled([1, 2], as: .bsp, policy: policy)
        expectNoDifference(state.run(.tile(.focus(direction: .right))).compactMap { effect in effect[case: \.warpCursor] }, pointer)
    }

    // --- [STRIP]

    @Test func aStripOpensWithTheFocusedWindowInView() {
        let windows = ([1, 2, 3] as [WindowSnapshot.ID]).map { id in DesktopFixtures.makeWindow(id: id) }
        var state = DesktopFixtures.makeState(windows: windows, focusedWindowID: 3)
        state.run(.workspace(.setLayoutMode(mode: .strip)))
        expectNoDifference(state.shown, [2: leftHalf, 3: rightHalf])
    }

    @Test func aStripNamesTheWindowsOutOfView() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1), DesktopFixtures.makeWindow(id: 2), DesktopFixtures.makeWindow(id: 3, title: "Music")])
        state.run(.workspace(.setLayoutMode(mode: .strip)))
        expectNoDifference(state.overlays.navigation[DesktopFixtures.primaryUUID]?.peeks.map(\.titles), [["Music"]])
    }

    @Test func aColumnTakesItsNeighborInBelowItsOwnWindowAndFocusesIt() {
        var state = tiled([1, 2, 3], as: .strip)
        state.run(.strip(.consume(direction: .right)))
        expectNoDifference(state.shown, [1: topLeft, 2: topLeft.offsetBy(dx: 0, dy: 520), 3: rightHalf])
        expectNoDifference(state.focusedWindowID, 2)
    }

    @Test func aTabbedColumnShowsItsFocusedWindowAlone() {
        var state = tiled([1, 2, 3], as: .strip)
        state.run(.strip(.consume(direction: .right)))
        let effects = state.run(.strip(.toggleTabbed))
        expectNoDifference(state.shown, [2: leftHalf, 3: rightHalf])
        #expect(effects.contains(.parkWindow(windowID: 1, displayBounds: DesktopFixtures.primaryDisplay.bounds)))
    }

    @Test func centeringAColumnEndsWithItInTheMiddle() throws {
        var state = tiled([1, 2, 3], as: .strip)
        state.run(.tile(.focus(direction: .right)))
        state.run(.strip(.centerColumn))
        let key = try #require(state.workspaceKey(for: 10))
        let motion = try #require(state.layoutWorkspaces[key]?.stripMotion)
        expectNoDifference(state.timers, [.stripMotion(key, revision: motion.revision)])
        _ = state.reduce(.stripMotionTick(workspace: key, motion: motion, elapsed: motion.duration))
        expectNoDifference(state.windows[2]?.frame, CGRect(x: 480, y: 40, width: 960, height: 1_040))
        expectNoDifference(state.timers, [])
    }

    @Test func nothingIsLeftToWaitForOnceTheControllerEnds() {
        var state = tiled([1, 2, 3], as: .strip)
        state.run(.tile(.focus(direction: .right)))
        state.run(.strip(.centerColumn))
        state.hover.window = 2
        _ = state.reduce(.shutdown)
        expectNoDifference(state.timers, [])
    }

    // --- [DROPS]

    @Test(
        arguments: [
            (CGPoint(x: 0, y: 560), false, [1: rightHalf, 2: leftHalf]), (CGPoint(x: 480, y: 40), false, [1: bottomHalf, 2: topHalf]), (CGPoint(x: 480, y: 1_080), false, [1: topHalf, 2: bottomHalf]),
            (CGPoint(x: 480, y: 560), false, [1: rightHalf, 2: leftHalf]), (CGPoint(x: 480, y: 560), true, [1: screen, 2: screen])
        ] as [(CGPoint, Bool, [WindowSnapshot.ID: CGRect])]) func aWindowDroppedOnATileTakesThatSideOfItOrTheWholePlace(point: CGPoint, stacks: Bool, expected: [WindowSnapshot.ID: CGRect])
    {
        var state = tiled([1, 2], as: .bsp)
        let target = DragDropTarget(WindowRecord(id: 1, ownerPID: 100, bounds: leftHalf), at: point, using: DragMonitorPolicy(stackAtCenter: stacks))
        [GesturePhase.began, .changed, .ended].forEach { phase in _ = state.reduce(.input(.dragHover(DesktopFixtures.hover(2, at: point, phase: phase, dropTarget: target)))) }
        expectNoDifference(state.shown, expected)
    }

    @Test func aDropIsPlannedAgainOnceTheLayoutChangedUnderAStillPointer() throws {
        var state = DesktopFixtures.makeState(windows: (1...3).map { id in DesktopFixtures.makeWindow(id: id) })
        _ = state.reduce(.execute(command: .workspace(.setLayoutMode(on: .space(id: 10), mode: .bsp))))
        let bounds = try #require(state.windows[1]?.frame)
        let guide = DragDropTarget(WindowRecord(id: 1, ownerPID: 100, bounds: bounds), at: CGPoint(x: bounds.minX, y: bounds.midY), using: .default)
        let hover = { (phase: GesturePhase) in DesktopEvent.input(.dragHover(DesktopFixtures.hover(2, at: CGPoint(x: bounds.minX, y: bounds.midY), phase: phase, dropTarget: guide))) }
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

    // --- [RULES]

    private func ruled(_ outcome: WindowRuleOutcome) -> DesktopState {
        var state = DesktopFixtures.makeState()
        state.rules = RuleMatcher(rules: [WindowRule(outcome: outcome, appBundlePattern: RulePattern(rawValue: "Term$"))])
        return state
    }

    @Test(arguments: [(true, [0.5]), (false, [0.5, 0.5])] as [(Bool, [Float])]) func aOneTimeRuleActsOnTheFirstWindowItMatchesAlone(isOneShot: Bool, opacities: [Float]) {
        var state = ruled(WindowRuleOutcome(opacity: 0.5, isOneShot: isOneShot))
        let effects = ([10, 11] as [WindowSnapshot.ID]).flatMap { id in state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: id, bundleID: "com.example.Term"))) }
        expectNoDifference(effects.compactMap { effect in effect[case: \.setWindowAlpha]?.alpha }, opacities)
    }

    @Test func aRuleSendsANewWindowOutOfSightToItsWorkspace() {
        var state = ruled(WindowRuleOutcome(workspaceSlot: 2))
        let effects = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 12, bundleID: "com.example.Term")))
        expectNoDifference(effects, [.parkWindow(windowID: 12, displayBounds: DesktopFixtures.primaryDisplay.bounds)])
        expectNoDifference(state.managed[12]?.home?.slot, 2)
    }

    @Test func theKeyOfAScratchpadShowsItWithFocusAndThenHidesIt() {
        var state = ruled(WindowRuleOutcome(workspaceSlot: 2, scratchpadName: "term"))
        let parked = DesktopEffect.parkWindow(windowID: 12, displayBounds: DesktopFixtures.primaryDisplay.bounds)
        let toggle = WindowCommand.workspace(.toggleScratchpad(name: "term"))
        let opened = state.reduce(.windowObserved(DesktopFixtures.makeWindow(id: 12, bundleID: "com.example.Term")))
        state.managed[12]?.isParked = true
        let shown = state.run(toggle)
        state.managed[12]?.isParked = false
        let hidden = state.run(toggle)
        expectNoDifference([opened, shown, hidden], [[parked], [.unparkWindow(windowID: 12, targetSpaceID: 10), .focusWindow(windowID: 12, pid: 100, sameAppHandoff: false)], [parked]])
    }

    // --- [VISIBILITY]

    @Test func missionControlHidesOverlaysAndRestoresFocusBorderWhenEnded() {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1)])
        _ = state.reduce(.execute(command: .switcher(.open(slot: 1))))
        #expect(state.interactionMode.is(\.switcher))

        _ = state.reduce(.windowServer(.missionControlChanged(active: true)))
        expectNoDifference(state.interactionMode, .idle)

        _ = state.reduce(.windowServer(.missionControlChanged(active: false)))
        expectNoDifference(state.overlays, DesktopOverlays(border: state.windows[1]))
    }

    @Test func switchingTheWorkspaceExchangesItsWindowsAndLeavesStickyOnes() throws {
        var state = DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: 1), DesktopFixtures.makeWindow(id: 2, isSticky: true), DesktopFixtures.makeWindow(id: 3)])
        let source = try #require(state.workspaceKey(for: 10, slot: 1))
        let destination = try #require(state.workspaceKey(for: 10, slot: 2))
        state.managed = [1: ManagedWindow(home: source), 2: ManagedWindow(home: source), 3: ManagedWindow(home: destination, isParked: true)]
        let effects = state.run(.workspace(.switchTo(slot: 2)))
        expectNoDifference(effects.compactMap { effect in effect[case: \.parkWindow]?.windowID }, [1])
        expectNoDifference(effects.compactMap { effect in effect[case: \.unparkWindow]?.windowID }, [3])
    }

    // --- [STASH]

    private let dragged = DesktopFixtures.makeWindow(id: 41, pid: 401, bundleID: "com.example.Finder", frame: CGRect(x: 600, y: 200, width: 400, height: 300))

    private func stashed(_ configure: (inout StashInteractionPolicy) -> Void = { _ in }) -> DesktopState {
        var policy = DesktopPolicy.standard
        configure(&policy.stash)
        let windows = [DesktopFixtures.makeWindow(id: 40, pid: 400, bundleID: "com.example.Notes", frame: home), dragged]
        var state = DesktopFixtures.makeState(windows: windows, policy: policy)
        state.run(.stash(edge: .left))
        return state
    }

    private func pointer(_ x: Int, at time: Int) -> DesktopEvent { .input(.pointerMoved(location: CGPoint(x: x, y: 250), timestamp: .milliseconds(time))) }

    private func drag(through steps: [(CGFloat, GesturePhase)]) -> [DesktopEvent] {
        let origin = CGPoint(x: dragged.frame.midX, y: dragged.frame.midY)
        let grip = DragGrip(window: WindowRecord(id: dragged.id.rawValue, ownerPID: dragged.pid, bounds: dragged.frame), origin: origin)
        return ([(origin.x, GesturePhase.began)] + steps).map { x, phase in .input(.dragHover(DragHoverEvent(grip: grip, cursor: CGPoint(x: x, y: origin.y), phase: phase))) }
    }

    private func frames(of state: DesktopState, after events: [DesktopEvent]) -> [CGRect?] {
        var state = state
        return events.map { event in
            _ = state.reduce(event)
            return state.windows[40]?.frame
        }
    }

    @Test func aPointerThatRestsAtTheEdgeBringsAStashedWindowOutUntilItLeaves() {
        let state = stashed()
        let hidden = state.windows[40]?.frame
        expectNoDifference(frames(of: state, after: [pointer(4, at: 100), .stashRevealDue(windowID: 40), pointer(900, at: 200)]), [hidden, revealed, hidden])
    }

    @Test func aPointerThatOnlyPassesTheEdgeBringsNothingOut() {
        let state = stashed()
        let hidden = state.windows[40]?.frame
        expectNoDifference(frames(of: state, after: [pointer(4, at: 100), pointer(900, at: 200), .stashRevealDue(windowID: 40)]), [hidden, hidden, hidden])
    }

    @Test(arguments: [(149, [.stashReveal(40)]), (150, [])] as [(Int, Set<DesktopTimer>)]) func thePointerIsReadOnceInAnInterval(time: Int, timers: Set<DesktopTimer>) {
        var state = stashed { stash in stash.hoverThrottle = .milliseconds(50) }
        [pointer(4, at: 100), pointer(900, at: time)].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.timers, timers)
    }

    @Test func aDragBringsAStashedWindowOutWhileItIsOverIt() {
        let state = stashed()
        let hidden = state.windows[40]?.frame
        expectNoDifference(frames(of: state, after: drag(through: [(4, .changed), (800, .changed)])), [hidden, revealed, hidden])
    }

    @Test func aWindowDroppedOnAStashedOneFocusesIt() {
        var state = stashed()
        expectNoDifference(drag(through: [(4, .changed), (4, .ended)]).flatMap { event in state.reduce(event) }.focused, [40])
    }

    @Test(arguments: [(true, [true, false]), (false, [false, false])] as [(Bool, [Bool])]) func anAppInFrontHasItsStashedWindowOutWhereAsked(follows: Bool, expected: [Bool]) {
        let state = stashed { stash in stash.revealOnApplicationActivate = follows }
        let activations = ([400, 401] as [pid_t]).map { pid in DesktopEvent.windowServer(.frontmostApplicationChanged(pid: pid)) }
        expectNoDifference(frames(of: state, after: activations).map { frame in frame == revealed }, expected)
    }

    @Test func aWindowReleasedOnAnotherSpaceGoesHomeOnceThatSpaceShows() {
        var state = stashed()
        state.activeSpaceByDisplay[DesktopFixtures.primaryUUID] = 99
        expectNoDifference(state.run(.unstash(edge: .left)), [])
        state.activeSpaceByDisplay[DesktopFixtures.primaryUUID] = 10
        expectNoDifference(state.reduce(.windowServer(.activeSpaceChanged)).written, [40: home])
    }

    @Test(arguments: [(true, [.writeFrames([FrameWriteRequest(windowID: 40, pid: 400, targetFrame: home, animates: false)])]), (false, [])] as [(Bool, [DesktopEffect])])
    func endingTheControllerPutsStashedWindowsBackAtOnceWhereAsked(restores: Bool, effects: [DesktopEffect]) {
        var state = stashed { stash in stash.restoreOnShutdown = restores }
        expectNoDifference(state.reduce(.shutdown), effects)
    }

    @Test func theOthersFillThePlaceOfAStashedWindowAndGiveItBack() {
        let bounds = DesktopFixtures.primaryDisplay.usableBounds
        var state = DesktopFixtures.makeState()
        _ = state.reduce(.windowsObserved([1, 2].map { id in DesktopFixtures.makeWindow(id: id) }))
        _ = state.reduce(.execute(command: .workspace(.setLayoutMode(mode: .bsp))))
        let halves = state.windows.mapValues(\.frame)

        _ = state.reduce(.execute(command: .stash(edge: .left), target: .window(id: 1)))
        expectNoDifference(state.windows[2]?.frame, bounds)

        let unstashed = state.reduce(.execute(command: .unstash(edge: .left)))
        expectNoDifference(state.windows.mapValues(\.frame), halves)
        let written = unstashed.compactMap { effect in effect[case: \.writeFrames] }.flatMap(\.self).map(\.windowID)
        expectNoDifference(written.sorted(), [1, 2])
    }

    // --- [ZONES]

    private func zoned(_ windows: [WindowSnapshot] = [], columns: Int = 2, policy: DesktopPolicy = .standard) -> DesktopState {
        var state = DesktopFixtures.makeState(windows: windows, policy: policy)
        state.run(.zones(.assign(layout: ZoneLayout(name: "Columns", kind: .columns(count: columns), spacing: 0, quickHotkey: 3), surface: surface)))
        return state
    }

    @Test(
        arguments: [(3, 1, ["Columns", nil], ["Columns"]), (3, 2, ["Rows", "Columns"], ["Columns"]), (3, nil, ["Columns", nil], ["Columns"]), (5, 1, ["Rows", nil], [])]
            as [(Int, Display.ID?, [String?], [String])]) func aNumberKeyPutsItsLayoutOnTheChosenDisplayAndNamesIt(key: Int, display: Display.ID?, layouts: [String?], named: [String])
    {
        var state = zoned()
        state.run(.zones(.assign(layout: ZoneLayout(name: "Rows", kind: .rows(count: 2), quickHotkey: 4), surface: surface)))
        expectNoDifference(state.run(.zones(.quickSwitch(hotkey: key, displayID: display))).toasts, named)
        expectNoDifference(state.displays.map { display in state.zones.layout(for: state.surfaceKey(for: display))?.name }, layouts)
    }

    @Test(arguments: [(false, [1, 2, 3]), (true, [2, 1, 3])] as [(Bool, [WindowSnapshot.ID?])]) func cyclingAZoneGoesOverTheWindowsStillInIt(reverse: Bool, expected: [WindowSnapshot.ID?]) {
        let ids: [WindowSnapshot.ID] = [1, 2, 3, 4]
        var state = zoned(ids.map { id in DesktopFixtures.makeWindow(id: id) })
        ids.forEach { id in state.run(.place(.zone(index: 0)), on: .window(id: id)) }
        state.run(.place(.zone(index: 1)), on: .window(id: 4))
        let focused = (1...3).map { _ in
            state.run(.zones(.cycleTab(surface: surface, zoneIndex: 0, reverse: reverse)))
            return state.focusedWindowID
        }
        expectNoDifference(focused, expected)
    }

    @Test(arguments: [("com.example.Browser", rightHalf), ("com.example.Docs", CGRect(x: 50, y: 50, width: 300, height: 300))]) func aNewWindowOpensInTheZoneItsAppUsedLast(
        bundleID: String, expected: CGRect
    ) {
        var state = zoned([DesktopFixtures.makeWindow(id: 1, bundleID: "com.example.Browser")])
        state.run(.place(.zone(index: 1)), on: .window(id: 1))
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
        var state = zoned([DesktopFixtures.makeWindow(id: 1, bundleID: "com.example.Browser"), DesktopFixtures.makeWindow(id: 2, bundleID: "com.example.Docs", frame: topLeft)])
        state.run(.place(.zone(index: 1)), on: .window(id: 1))
        let display = Display(
            configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1_280, height: 800), uuid: DesktopFixtures.primaryUUID, isMain: true),
            usableBounds: CGRect(x: 0, y: 40, width: 1_280, height: 760))
        let effects = state.reduce(.displaysChanged(displays: [display], activeDisplayID: 1, spacesByDisplay: [DesktopFixtures.primaryUUID: 10]))
        expectNoDifference(effects.written, [1: CGRect(x: 640, y: 40, width: 640, height: 760), 2: CGRect(x: 0, y: 40, width: 640, height: 380)])
    }

    @Test func zoneEditorCommitsUpdatedLayout() {
        var state = DesktopFixtures.makeState()

        _ = state.reduce(.execute(command: .zones(.edit(surface: surface))))
        expectNoDifference(state.overlays.panel?.zoneEditor?.surface, surface)

        let edited = ZoneLayout(name: "Priority Focus", kind: .priorityGrid(count: 3), spacing: 12, quickHotkey: 1)
        _ = state.reduce(.execute(command: .zones(.assign(layout: edited, surface: surface))))

        expectNoDifference(state.interactionMode, .idle)
        expectNoDifference(state.zones.layout(for: surface)?.id, edited.id)
    }

    // --- [WORKSPACE_LAYOUTS]

    private static let layoutID = WorkspaceLayoutSnapshot.ID(DesktopFixtures.secondaryUUID)

    private func applying(_ apps: [WorkspaceAppSnapshot]) -> (effects: [DesktopEffect], state: DesktopState) {
        var state = zoned([DesktopFixtures.makeWindow(id: 50, frame: leftHalf)], columns: 4)
        state.run(.workspace(.save(layout: WorkspaceLayoutSnapshot(id: Self.layoutID, name: "Coding", displays: state.displays, apps: apps))))
        return (state.run(.workspace(.apply(id: Self.layoutID))), state)
    }

    @Test func aCaptureStoresTheZonesAWindowFills() {
        var state = zoned([DesktopFixtures.makeWindow(id: 50, frame: leftHalf)], columns: 4)
        let stored = state.run(.workspace(.capture(name: "Coding", id: Self.layoutID))).compactMap { effect in effect[case: \.persistWorkspaceLayout] }
        expectNoDifference(stored.map { layout in layout.apps.map(\.zoneIndices) }, [[[0, 1]]])
    }

    @Test(arguments: [([2, 3], rightHalf), ([], topLeft), ([3, 4], topLeft)] as [([Int], CGRect)]) func aLayoutPutsAWindowInItsZonesOrWhereTheyAreGoneAtItsShareOfTheDisplay(
        zones: [Int], expected: CGRect
    ) {
        let app = WorkspaceAppSnapshot(bundleID: "com.example.Editor", displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 0.5, height: 0.5), zoneIndices: zones)
        expectNoDifference(applying([app]).state.windows[50]?.frame, expected)
    }

    @Test(
        arguments: [(.file(url: URL(filePath: "/tmp/guide.pdf")), .file(url: URL(filePath: "/tmp/guide.pdf"))), (nil, .appBundle(bundleID: "com.example.Docs"))]
            as [(WorkspaceLaunchTarget?, WorkspaceLaunchTarget)]) func aLayoutOpensOnlyTheAppsWithoutAWindow(target: WorkspaceLaunchTarget?, expected: WorkspaceLaunchTarget)
    {
        let apps = ["com.example.Editor", "com.example.Docs"].map { bundleID in
            WorkspaceAppSnapshot(bundleID: bundleID, displayUUID: DesktopFixtures.primaryUUID, normalizedFrame: CGRect(x: 0, y: 0, width: 1, height: 1), launchTarget: target)
        }
        expectNoDifference(applying(apps).effects.filter { effect in effect.is(\.launchTarget) }, [.launchTarget(target: expected, bundleID: "com.example.Docs")])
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
