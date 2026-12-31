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

// --- [VALUES] --------------------------------------------------------------------------

private let home = CGRect(x: 300, y: 200, width: 500, height: 400)
private let revealed = CGRect(x: 0, y: 200, width: 500, height: 400)

// --- [TESTS] ---------------------------------------------------------------------------

struct StashTests {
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
        return ([(origin.x, GesturePhase.began)] + steps).map { x, phase in dragged.hover(at: CGPoint(x: x, y: origin.y), phase: phase) }
    }

    private func frames(of state: DesktopState, after events: [DesktopEvent]) -> [CGRect?] {
        var state = state
        return events.map { event in
            _ = state.reduce(event)
            return state.windows[40]?.frame
        }
    }

    @Test func aPointerThatRestsAtTheEdgeBringsAStashedWindowOutUntilItLeaves() throws {
        let state = stashed()
        let window = try #require(state.windows[40])
        let hidden = window.frame
        expectNoDifference(frames(of: state, after: [pointer(4, at: 100), .stashRevealDue(window: window), pointer(900, at: 200)]), [hidden, revealed, hidden])
    }

    @Test func aPointerThatOnlyPassesTheEdgeBringsNothingOut() throws {
        let state = stashed()
        let window = try #require(state.windows[40])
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

    @Test(arguments: [(true, [.writeFrames([FrameWriteRequest(windowID: 40, pid: 400, targetFrame: home, ownerConnection: 8, animates: false)])]), (false, [])] as [(Bool, [DesktopEffect])])
    func endingTheControllerPutsStashedWindowsBackAtOnceWhereAsked(restores: Bool, effects: [DesktopEffect]) {
        var state = stashed { stash in stash.restoreOnShutdown = restores }
        expectNoDifference(state.reduce(.shutdown), effects)
    }

    @Test func theOthersFillThePlaceOfAStashedWindowAndGiveItBack() {
        let bounds = DesktopFixtures.primaryDisplay.usableBounds
        var state = DesktopFixtures.makeState()
        _ = state.reduce(.windowsObserved([1, 2].map { id in DesktopFixtures.makeWindow(id: id) }))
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
