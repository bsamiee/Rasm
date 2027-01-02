internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Pointer
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct TilingTests {
    private func tiled(_ ids: [WindowSnapshot.ID], as mode: LayoutMode, policy: DesktopPolicy = .standard) -> DesktopState {
        var state = DesktopState(ids.map { id in WindowSnapshot(id) }, policy: policy)
        state.run(.workspace(.setLayoutMode(mode: mode)))
        return state
    }

    // --- [TILING]

    @Test func aWindowTakesHalfOfTheLastTileAcrossItsLongerSide() { expectNoDifference(tiled([1, 2, 3], as: .bsp).shown, [1: leftHalf, 2: topRight, 3: bottomRight]) }

    @Test(arguments: [LayoutMode.bsp, .dwindle, .containers]) func windowsThatAreOpenAreTiledAsIfTheyHadOpenedInTurn(mode: LayoutMode) {
        let ids: [WindowSnapshot.ID] = [1, 2, 3, 4, 5]
        var state = tiled([], as: mode)
        ids.forEach { id in _ = state.reduce(.windowsObserved([WindowSnapshot(id)])) }
        expectNoDifference(tiled(ids, as: mode).shown, state.shown)
    }

    @Test(arguments: [(2, .left, 1), (2, .down, 3), (3, .up, 2), (1, .left, 1)] as [(WindowSnapshot.ID, Direction, WindowSnapshot.ID)]) func anArrowFocusesTheTileThatWay(
        start: WindowSnapshot.ID, direction: Direction, expected: WindowSnapshot.ID
    ) {
        var state = tiled([1, 2, 3], as: .bsp)
        _ = state.reduce(.focusObserved(.success(start)))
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
        let windows = ([1, 2, 3] as [WindowSnapshot.ID]).map { id in WindowSnapshot(id) }
        var state = DesktopState(windows, focusedWindowID: 3)
        state.run(.workspace(.setLayoutMode(mode: .strip)))
        expectNoDifference(state.shown, [2: leftHalf, 3: rightHalf])
    }

    @Test func aStripNamesTheWindowsOutOfView() {
        var state = DesktopState([WindowSnapshot(1), WindowSnapshot(2), WindowSnapshot(3, title: "Music")])
        state.run(.workspace(.setLayoutMode(mode: .strip)))
        expectNoDifference(state.overlays.navigation[primaryDisplay.uuid]?.margins.map(\.titles), [["Music"]])
    }

    @Test func aColumnTakesItsNeighborInBelowItsOwnWindowAndFocusesIt() {
        var state = tiled([1, 2, 3], as: .strip)
        state.run(.strip(.consume(direction: .right)))
        expectNoDifference(state.shown, [1: topLeft, 2: bottomLeft, 3: rightHalf])
        expectNoDifference(state.focusedWindowID, 2)
    }

    @Test func aTabbedColumnShowsItsFocusedWindowAlone() throws {
        var state = tiled([1, 2, 3], as: .strip)
        state.run(.strip(.consume(direction: .right)))
        let effects = state.run(.strip(.toggleTabbed))
        expectNoDifference(state.shown, [2: leftHalf, 3: rightHalf])
        let hidden = try #require(effects.compactMap { effect in effect[case: \.hideWindow] }.first)
        expectNoDifference(hidden.window.id, 1)
        expectNoDifference(hidden.displayBounds, primaryDisplay.bounds)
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

    @Test func nothingIsLeftToWaitForOnceTheControllerEnds() throws(any Error) {
        var state = tiled([1, 2, 3], as: .strip)
        state.run(.tile(.focus(direction: .right)))
        state.run(.strip(.centerColumn))
        state.hover.window = 2
        let key = try #require(state.workspaceKey(for: 10))
        let interrupted = try #require(state.layoutWorkspaces[key]?.stripMotion)
        _ = state.reduce(.shutdown)
        let stopped = state.shown
        let late = state.reduce(.stripMotionTick(workspace: key, motion: interrupted, elapsed: interrupted.duration))
        #expect(late.flatMap(\.writes).isEmpty)
        expectNoDifference(state.shown, stopped)
        expectNoDifference(state.timers, [])
    }

    // --- [DROPS]

    @Test(
        arguments: [
            (CGPoint(x: 0, y: 560), false, [1: rightHalf, 2: leftHalf]), (CGPoint(x: 480, y: 40), false, [1: bottomHalf, 2: topHalf]), (CGPoint(x: 480, y: 1_080), false, [1: topHalf, 2: bottomHalf]),
            (CGPoint(x: 480, y: 560), false, [1: rightHalf, 2: leftHalf]), (CGPoint(x: 480, y: 560), true, [1: usableScreen, 2: usableScreen])
        ] as [(CGPoint, Bool, [WindowSnapshot.ID: CGRect])]) func aWindowDroppedOnATileTakesThatSideOfItOrTheWholePlace(point: CGPoint, stacks: Bool, expected: [WindowSnapshot.ID: CGRect]) throws
    {
        var state = tiled([1, 2], as: .bsp)
        let (dropped, dragged) = try (#require(state.windows[1]), #require(state.windows[2]))
        let target = DragDropTarget(dropped.record(), at: point, using: DragMonitorPolicy(stackAtCenter: stacks))
        [GesturePhase.began, .changed, .ended].forEach { phase in _ = state.reduce(dragged.hover(at: point, phase: phase, dropTarget: target)) }
        expectNoDifference(state.shown, expected)
    }

    @Test func aDropIsPlannedAgainOnceTheLayoutChangedUnderAStillPointer() throws {
        var state = DesktopState((1...3).map { id in WindowSnapshot(id) })
        state.run(.workspace(.setLayoutMode(on: .space(id: 10), mode: .bsp)))
        let (dropped, dragged) = try (#require(state.windows[1]), #require(state.windows[2]))
        let point = CGPoint(x: dropped.frame.minX, y: dropped.frame.midY)
        let guide = DragDropTarget(dropped.record(), at: point, using: .default)
        let hover = { (phase: GesturePhase) in dragged.hover(at: point, phase: phase, dropTarget: guide) }
        [GesturePhase.began, .changed].forEach { phase in _ = state.reduce(hover(phase)) }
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
}
