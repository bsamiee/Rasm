internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import IdentifiedCollections
internal import Tagged
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let screen = Display(configuration: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800)), usableBounds: CGRect(x: 0, y: 0, width: 1000, height: 800))
private let beside = Display(configuration: .init(id: 2, bounds: CGRect(x: 1000, y: 0, width: 2000, height: 1600)), usableBounds: CGRect(x: 1000, y: 0, width: 2000, height: 1600))
private let departure = CGRect(x: 100, y: 100, width: 400, height: 300)

private func placement(at x: Double) -> WindowPlacement { WindowPlacement(frame: CGRect(x: x, y: 0, width: 300, height: 800), bounds: screen.usableBounds) }

private func stashed(_ number: CGWindowID, edge: Direction = .left) -> StashedWindow<CGWindowID> {
    StashedWindow(id: number, edge: edge, restoredFrame: departure, displayID: screen.id, peekWidth: 20)
}

private func decided(
    _ request: WindowLayoutAction, in state: ApplicationSession.ArrangementState = .init(), among displays: [Display] = [screen, beside]
) throws(AutomationError) -> ApplicationSession.ArrangementState.Decision { try state.decision(for: request, on: 4, departing: departure, among: displays) }

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowLayoutActionTests {
    private static let steps = [placement(at: 0), placement(at: 300), placement(at: 0), placement(at: 600)]

    @Test(arguments: [(.advance, 3), (.retainCurrent, 2)] as [(CycleTransition, Int)]) func aCycleGoesOnFromTheOccurrenceItReachedAndNotFromAnEqualFrame(
        transition: CycleTransition, occurrence: Int
    ) throws {
        var state = ApplicationSession.ArrangementState()
        state.cycles[4] = CycleProgress(cursors: ["sides": .init(step: Self.steps[2], index: 2)])
        let decision = try decided(.cycle(id: "sides", placements: Self.steps, transition: transition), in: state)
        expectNoDifference(decision.frame, Self.steps[occurrence].frame)
        expectNoDifference(decision.effect, .cycle(id: "sides", occurrence: occurrence, transition: transition))
    }

    @Test func aStashNamesOnlyTheWindowsThatShareItsEdge() throws {
        var state = ApplicationSession.ArrangementState()
        state.stash = [stashed(7), stashed(8, edge: .right)]
        let parked = WindowPlacement(frame: departure, bounds: screen.usableBounds)
        let decision = try decided(.stash(parked, display: screen, edge: .left, peek: 20), in: state)
        expectNoDifference(decision.effect, .stash(stashed(4), evicting: [stashed(7)]))
        expectNoDifference(decision.frame, stashed(4).frame(in: screen.usableBounds))
        #expect(throws: AutomationError.outsideDisplays) { try decided(.stash(parked, display: beside, edge: .left, peek: 20), in: state, among: [screen]) }
    }

    @Test func aRestoreTakesTheStashedFrameBeforeTheFirstOneFittedToItsDisplay() throws {
        var state = ApplicationSession.ArrangementState()
        #expect(throws: AutomationError.absent) { try decided(.restore(display: beside), in: state) }
        state.histories[4] = WindowHistory(from: departure, in: screen.usableBounds)
        expectNoDifference(try decided(.restore(display: beside), in: state).frame, CGRect(x: 1200, y: 200, width: 800, height: 600))
        state.stash = [stashed(4)]
        expectNoDifference(try decided(.restore(display: beside), in: state).frame, departure)
        #expect(throws: AutomationError.outsideDisplays) { try decided(.restore(display: beside), in: state, among: [screen]) }
    }
}
