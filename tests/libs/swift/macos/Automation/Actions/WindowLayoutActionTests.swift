internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import IdentifiedCollections
internal import Tagged
internal import Testing

@testable internal import Automation

// --- [FIXTURES] ------------------------------------------------------------------------

private let screen = Display(unobstructed: .init(id: 1, bounds: CGRect(x: 0, y: 0, width: 1000, height: 800)))
private let beside = Display(unobstructed: .init(id: 2, bounds: CGRect(x: 1000, y: 0, width: 2000, height: 1600)))
private let departure = CGRect(x: 100, y: 100, width: 400, height: 300)

private func placement(at x: Double) -> WindowPlacement { WindowPlacement(frame: CGRect(x: x, y: 0, width: 300, height: 800), bounds: screen.usableBounds) }

private func hidden(_ number: CGWindowID, beyond edge: Direction = .left) -> EdgeHiddenWindow<CGWindowID> {
    EdgeHiddenWindow(id: number, edge: edge, restoredFrame: departure, displayID: screen.id, exposedExtent: 20)
}

private func decided(
    _ request: WindowLayoutAction, in layout: ApplicationSession.WindowLayout = .init(), hiding others: IdentifiedArrayOf<EdgeHiddenWindow<CGWindowID>> = [],
    among displays: [Display] = [screen, beside]
) throws(AutomationError) -> ApplicationSession.WindowLayout.Decision { try layout.decision(for: request, on: 4, departing: departure, among: displays, hiding: others) }

// --- [TESTS] ---------------------------------------------------------------------------

struct WindowLayoutActionTests {
    private static let steps = [placement(at: 0), placement(at: 300), placement(at: 0), placement(at: 600)]

    @Test(arguments: [(.advance, 3), (.retainCurrent, 2)] as [(CycleTransition, Int)]) func aCycleGoesOnFromTheOccurrenceItReachedAndNotFromAnEqualFrame(
        transition: CycleTransition, occurrence: Int
    ) throws {
        let layout = ApplicationSession.WindowLayout(cycle: CycleProgress(cursors: ["sides": .init(step: Self.steps[2], index: 2)]))
        let decision = try decided(.cycle(id: "sides", placements: Self.steps, transition: transition), in: layout)
        expectNoDifference(decision.frame, Self.steps[occurrence].frame)
        expectNoDifference(decision.layout.cycle.cursors["sides"]?.index, occurrence)
    }

    @Test func aPlacementKeepsTheFrameItReachedAndUndoesToTheOneItLeft() throws {
        let reached = CGRect(x: 0, y: 0, width: 310, height: 800)
        let settled = try decided(.place(placement(at: 0))).settled(at: reached)
        expectNoDifference([settled.history?.appliedFrame, settled.history?.undoFrame], [reached, departure])
    }

    @Test func hidingDisplacesOnlyTheWindowsThatShareItsEdge() throws {
        let others = IdentifiedArray(uniqueElements: [hidden(7), hidden(8, beyond: .right)])
        let decision = try decided(.hide(beyond: .left, of: screen, exposing: 20), hiding: others)
        expectNoDifference(decision.layout.hidden, hidden(4))
        expectNoDifference(decision.displaced, [hidden(7)])
        expectNoDifference(decision.frame, CGRect(x: -380, y: 100, width: 400, height: 300))
        #expect(throws: AutomationError.outsideDisplays) { try decided(.hide(beyond: .left, of: beside, exposing: 20), hiding: others, among: [screen]) }
    }

    @Test func aHiddenWindowIsRevealedAndHiddenAgainAtItsEdge() throws {
        #expect(throws: AutomationError.absent) { try decided(.reveal()) }
        let shown = try decided(.reveal(), in: .init(hidden: hidden(4)))
        expectNoDifference(shown.frame, CGRect(x: 0, y: 100, width: 400, height: 300))
        expectNoDifference(try decided(.reveal(false), in: shown.layout).frame, CGRect(x: -380, y: 100, width: 400, height: 300))
    }

    @Test func aRestoreTakesTheHiddenFrameBeforeTheFirstOneFittedToItsDisplay() throws {
        #expect(throws: AutomationError.absent) { try decided(.restore(display: beside)) }
        var layout = ApplicationSession.WindowLayout(history: WindowHistory(from: departure, in: screen.usableBounds))
        expectNoDifference(try decided(.restore(display: beside), in: layout).frame, CGRect(x: 1200, y: 200, width: 800, height: 600))
        layout.hidden = hidden(4)
        expectNoDifference(try decided(.restore(display: beside), in: layout).frame, departure)
        #expect(throws: AutomationError.outsideDisplays) { try decided(.restore(display: beside), in: layout, among: [screen]) }
    }
}
