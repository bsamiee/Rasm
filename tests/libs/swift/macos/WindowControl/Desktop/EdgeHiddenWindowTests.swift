internal import CasePathsCore
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import IdentifiedCollections
internal import Pointer
internal import Tagged
internal import Testing
internal import WindowServer

@testable internal import WindowControl

// --- [TESTS] ---------------------------------------------------------------------------

struct EdgeHiddenWindowTests {
    private let notes = WindowSnapshot(40, pid: 400, bundleID: "com.example.Notes", frame: CGRect(x: 300, y: 200, width: 500, height: 400))
    private let dragged = WindowSnapshot(41, pid: 401, bundleID: "com.example.Finder", frame: CGRect(x: 600, y: 200, width: 400, height: 300))
    private var revealed: CGRect { notes.frame.offsetBy(dx: -notes.frame.minX, dy: 0) }

    private func edgeHidden(_ configure: (inout EdgeHideInteractionPolicy) -> Void = { _ in }) -> DesktopState {
        var policy = DesktopPolicy.standard
        configure(&policy.edgeHiding)
        var state = DesktopState([notes, dragged], policy: policy)
        state.run(.hideAtEdge(edge: .left))
        return state
    }

    private func pointer(_ x: Int, at time: Int) -> DesktopEvent { .input(.pointerMoved(location: CGPoint(x: x, y: 250), timestamp: .milliseconds(time))) }

    private func drag(through steps: [(CGFloat, GesturePhase)]) -> [DesktopEvent] {
        let origin = CGPoint(x: dragged.frame.midX, y: dragged.frame.midY)
        return ([(origin.x, GesturePhase.began)] + steps).map { x, phase in dragged.hover(at: CGPoint(x: x, y: origin.y), phase: phase) }
    }

    private func frames(of state: DesktopState, after events: [DesktopEvent]) -> [CGRect?] {
        var state = state
        return events.map { event in
            _ = state.reduce(event)
            return state.windows[notes.id]?.frame
        }
    }

    @Test func aPointerThatRestsAtTheEdgeRevealsAHiddenWindowUntilItLeaves() throws {
        let state = edgeHidden()
        let window = try #require(state.windows[notes.id])
        let hidden = window.frame
        expectNoDifference(frames(of: state, after: [pointer(4, at: 100), .edgeRevealDue(window: window), pointer(900, at: 200)]), [hidden, revealed, hidden])
    }

    @Test func aPointerThatOnlyPassesTheEdgeRevealsNothing() throws {
        let state = edgeHidden()
        let window = try #require(state.windows[notes.id])
        let hidden = window.frame
        expectNoDifference(frames(of: state, after: [pointer(4, at: 100), pointer(900, at: 200), .edgeRevealDue(window: window)]), [hidden, hidden, hidden])
    }

    @Test(arguments: [(149, [.edgeReveal(40)]), (150, [])] as [(Int, Set<DesktopTimer>)]) func thePointerIsReadOnceInAnInterval(time: Int, timers: Set<DesktopTimer>) {
        var state = edgeHidden { edgeHidden in edgeHidden.hoverThrottle = .milliseconds(50) }
        [pointer(4, at: 100), pointer(900, at: time)].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.timers, timers)
    }

    @Test func aDragRevealsAHiddenWindowWhileItIsOverIt() {
        let state = edgeHidden()
        let hidden = state.windows[notes.id]?.frame
        expectNoDifference(frames(of: state, after: drag(through: [(4, .changed), (800, .changed)])), [hidden, revealed, hidden])
    }

    @Test func aWindowDroppedOnAHiddenOneFocusesIt() {
        var state = edgeHidden()
        expectNoDifference(drag(through: [(4, .changed), (4, .ended)]).flatMap { event in state.reduce(event) }.focused, [notes.id])
    }

    @Test(arguments: [(true, [true, false]), (false, [false, false])] as [(Bool, [Bool])]) func anAppInFrontRevealsItsHiddenWindowWhereAsked(follows: Bool, expected: [Bool]) {
        let state = edgeHidden { edgeHidden in edgeHidden.revealOnApplicationActivate = follows }
        let activations = [notes, dragged].map { DesktopEvent.windowServer(.frontmostApplicationChanged(pid: $0.pid)) }
        expectNoDifference(frames(of: state, after: activations).map { frame in frame == revealed }, expected)
    }

    @Test func aWindowReleasedOnAnotherSpaceGoesHomeOnceThatSpaceShows() {
        var state = edgeHidden()
        state.activeSpaceByDisplay[primaryDisplay.uuid] = 99
        expectNoDifference(state.run(.restoreFromEdge(edge: .left)), [])
        state.activeSpaceByDisplay[primaryDisplay.uuid] = primarySurface.spaceID
        expectNoDifference(state.reduce(.windowServer(.activeSpaceChanged)).written, [notes.id: notes.frame])
    }

    @Test func aCommandThatNamesNoEdgeRestoresTheWindowsOfEveryEdge() {
        var state = edgeHidden()
        state.run(.hideAtEdge(edge: .right), on: .window(id: dragged.id))
        expectNoDifference(state.run(.restoreFromEdge()).written, [notes.id: notes.frame, dragged.id: dragged.frame])
    }

    @Test func aWindowHidesAtTheEdgeOfTheDisplayNamedAndComesBackToItsOwn() {
        var state = DesktopState([notes, dragged])
        state.run(.hideAtEdge(edge: .right, display: .direction(direction: .right)), on: .window(id: notes.id))
        expectNoDifference(state.edgeHidden[id: notes.id]?.displayID, secondaryDisplay.id)
        expectNoDifference(state.run(.restoreFromEdge()).written, [notes.id: notes.frame])
    }

    @Test(arguments: [true, false]) func endingTheControllerRestoresHiddenWindowsAtOnceWhereAsked(restores: Bool) {
        var state = edgeHidden { edgeHidden in edgeHidden.restoreOnShutdown = restores }
        let restore = FrameWriteRequest(notes.record(), to: notes.frame, animates: false, expectedProcess: notes.process)
        expectNoDifference(state.reduce(.shutdown), restores ? [.writeFrames([restore])] : [])
    }

    @Test func theOthersFillThePlaceOfAHiddenWindowAndGiveItBack() {
        let bounds = primaryDisplay.usableBounds
        var state = DesktopState([])
        _ = state.reduce(.windowsObserved([1, 2].map { id in WindowSnapshot(id) }))
        state.run(.workspace(.setLayoutMode(mode: .bsp)))
        let halves = state.windows.mapValues(\.frame)

        state.run(.hideAtEdge(edge: .left), on: .window(id: 1))
        expectNoDifference(state.windows[2]?.frame, bounds)

        let restored = state.run(.restoreFromEdge(edge: .left))
        expectNoDifference(state.windows.mapValues(\.frame), halves)
        let written = restored.compactMap { effect in effect[case: \.writeFrames] }.flatMap(\.self).map(\.windowID)
        expectNoDifference(written.sorted(), [1, 2])
    }
}
