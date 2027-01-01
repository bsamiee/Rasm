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

struct StashTests {
    private let notes = WindowSnapshot(40, pid: 400, bundleID: "com.example.Notes", frame: CGRect(x: 300, y: 200, width: 500, height: 400))
    private let dragged = WindowSnapshot(41, pid: 401, bundleID: "com.example.Finder", frame: CGRect(x: 600, y: 200, width: 400, height: 300))
    private var revealed: CGRect { notes.frame.offsetBy(dx: -notes.frame.minX, dy: 0) }

    private func stashed(_ configure: (inout StashInteractionPolicy) -> Void = { _ in }) -> DesktopState {
        var policy = DesktopPolicy.standard
        configure(&policy.stash)
        var state = DesktopState([notes, dragged], policy: policy)
        state.run(.stash(edge: .left))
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

    @Test func aPointerThatRestsAtTheEdgeBringsAStashedWindowOutUntilItLeaves() throws {
        let state = stashed()
        let window = try #require(state.windows[notes.id])
        let hidden = window.frame
        expectNoDifference(frames(of: state, after: [pointer(4, at: 100), .stashRevealDue(window: window), pointer(900, at: 200)]), [hidden, revealed, hidden])
    }

    @Test func aPointerThatOnlyPassesTheEdgeBringsNothingOut() throws {
        let state = stashed()
        let window = try #require(state.windows[notes.id])
        let hidden = window.frame
        expectNoDifference(frames(of: state, after: [pointer(4, at: 100), pointer(900, at: 200), .stashRevealDue(window: window)]), [hidden, hidden, hidden])
    }

    @Test(arguments: [(149, [.stashReveal(40)]), (150, [])] as [(Int, Set<DesktopTimer>)]) func thePointerIsReadOnceInAnInterval(time: Int, timers: Set<DesktopTimer>) {
        var state = stashed { stash in stash.hoverThrottle = .milliseconds(50) }
        [pointer(4, at: 100), pointer(900, at: time)].forEach { event in _ = state.reduce(event) }
        expectNoDifference(state.timers, timers)
    }

    @Test func aDragBringsAStashedWindowOutWhileItIsOverIt() {
        let state = stashed()
        let hidden = state.windows[notes.id]?.frame
        expectNoDifference(frames(of: state, after: drag(through: [(4, .changed), (800, .changed)])), [hidden, revealed, hidden])
    }

    @Test func aWindowDroppedOnAStashedOneFocusesIt() {
        var state = stashed()
        expectNoDifference(drag(through: [(4, .changed), (4, .ended)]).flatMap { event in state.reduce(event) }.focused, [notes.id])
    }

    @Test(arguments: [(true, [true, false]), (false, [false, false])] as [(Bool, [Bool])]) func anAppInFrontHasItsStashedWindowOutWhereAsked(follows: Bool, expected: [Bool]) {
        let state = stashed { stash in stash.revealOnApplicationActivate = follows }
        let activations = [notes, dragged].map { DesktopEvent.windowServer(.frontmostApplicationChanged(pid: $0.pid)) }
        expectNoDifference(frames(of: state, after: activations).map { frame in frame == revealed }, expected)
    }

    @Test func aWindowReleasedOnAnotherSpaceGoesHomeOnceThatSpaceShows() {
        var state = stashed()
        state.activeSpaceByDisplay[primaryDisplay.uuid] = 99
        expectNoDifference(state.run(.unstash(edge: .left)), [])
        state.activeSpaceByDisplay[primaryDisplay.uuid] = primarySurface.spaceID
        expectNoDifference(state.reduce(.windowServer(.activeSpaceChanged)).written, [notes.id: notes.frame])
    }

    @Test(arguments: [true, false]) func endingTheControllerPutsStashedWindowsBackAtOnceWhereAsked(restores: Bool) {
        var state = stashed { stash in stash.restoreOnShutdown = restores }
        let restore = FrameWriteRequest(notes.record(), to: notes.frame, animates: false, expectedProcess: notes.process)
        expectNoDifference(state.reduce(.shutdown), restores ? [.writeFrames([restore])] : [])
    }

    @Test func theOthersFillThePlaceOfAStashedWindowAndGiveItBack() {
        let bounds = primaryDisplay.usableBounds
        var state = DesktopState([])
        _ = state.reduce(.windowsObserved([1, 2].map { id in WindowSnapshot(id) }))
        state.run(.workspace(.setLayoutMode(mode: .bsp)))
        let halves = state.windows.mapValues(\.frame)

        state.run(.stash(edge: .left), on: .window(id: 1))
        expectNoDifference(state.windows[2]?.frame, bounds)

        let unstashed = state.run(.unstash(edge: .left))
        expectNoDifference(state.windows.mapValues(\.frame), halves)
        let written = unstashed.compactMap { effect in effect[case: \.writeFrames] }.flatMap(\.self).map(\.windowID)
        expectNoDifference(written.sorted(), [1, 2])
    }
}
