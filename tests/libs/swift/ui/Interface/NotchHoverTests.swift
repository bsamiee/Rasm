internal import AppKit
internal import CustomDump
internal import Foundation
internal import Pointer
internal import Testing

@testable internal import Interface

private let strip = CGRect(x: 600, y: 860, width: 200, height: 40)
private let open = CGRect(x: 500, y: 700, width: 400, height: 200)

private func notch(_ events: NotchHover.Event..., in region: CGRect = open) -> NotchHover {
    events.reduce(into: NotchHover()) { notch, event in notch.receive(event, in: region, dwell: .immediate, at: 100) }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Test(arguments: [(700, 900, true), (600, 860, true), (800, 900, true), (700, 900.5, false), (599, 880, false)] as [(CGFloat, CGFloat, Bool)]) func aPointerAgainstTheTopOfTheScreenOpensTheNotch(
    x: CGFloat, y: CGFloat, opens: Bool
) { #expect(notch(.moved(to: CGPoint(x: x, y: y)), in: strip).isOpen == opens) }

@Test func aNotchThatShrinksUnderARestingPointerStaysUntilThePointerMoves() {
    var hover = notch(.moved(to: CGPoint(x: 700, y: 720)))
    let smaller = CGRect(x: 500, y: 800, width: 400, height: 100)
    hover.receive(.regionChanged(under: CGPoint(x: 700, y: 720)), in: smaller, dwell: .immediate, at: 101)
    #expect(hover.isOpen)
    hover.receive(.moved(to: CGPoint(x: 701, y: 720)), in: smaller, dwell: .immediate, at: 101)
    #expect(!hover.isOpen)
}

@Test func aNotchThatGrowsUnderARestingPointerOpens() { #expect(notch(.regionChanged(under: CGPoint(x: 520, y: 720))).isOpen) }

@Test func aPopoverOfTheNotchKeepsItOpenAndOpensNoClosedOne() {
    let popover = NotchHover.Event.moved(to: CGPoint(x: 700, y: 400), isOverOwnWindow: true)
    #expect(notch(.moved(to: CGPoint(x: 700, y: 880)), popover).isOpen)
    #expect(!notch(popover).isOpen)
}

@Test func theLastHoldDecidesWhereThePointerIsByThen() {
    let (first, second) = (UUID(), UUID())
    let inside = NotchHover.Event.moved(to: CGPoint(x: 700, y: 880))
    let outside = NotchHover.Event.moved(to: .zero)
    #expect(notch(inside, .held(first), .held(second), outside, .released(first)).isOpen)
    #expect(!notch(inside, .held(first), .held(second), outside, .released(first), .released(second)).isOpen)
    #expect(notch(outside, .held(first), inside, .released(first)).isOpen)
}

@Test(arguments: [(100.1, false), (100.39, false), (100.5, true)] as [(TimeInterval, Bool)]) func aPressMeantForTheStripReachesNothingThatJustGrewUnderIt(time: TimeInterval, isTaken: Bool) {
    let (pointer, hold) = (NotchHover.Event.moved(to: CGPoint(x: 700, y: 880)), NotchHover.Event.held(UUID()))
    #expect(notch(pointer).acceptsPress(at: time, after: .milliseconds(400)) == isTaken)
    #expect(notch(pointer, hold).acceptsPress(at: time, after: .milliseconds(400)) == isTaken)
    #expect(notch(hold, pointer).acceptsPress(at: time, after: .milliseconds(400)))
    #expect(notch(.opened).acceptsPress(at: time, after: .milliseconds(400)))
}

@Test(
    arguments: [(40, 60, 100, 100, .split), (120, 60, 100, 200, .gathered(.trailing)), (60, 120, 200, 100, .gathered(.leading)), (120, 60, 100, 100, .split), (0, 0, 0, 0, .split)]
        as [(CGFloat, CGFloat, CGFloat, CGFloat, NotchArrangement)]) func partsOfAStripMoveToTheSideThatHoldsThemBoth(
        leading: CGFloat, trailing: CGFloat, before: CGFloat, after: CGFloat, arrangement: NotchArrangement
    )
{ #expect(NotchArrangement(leading: leading, trailing: trailing, before: before, after: after) == arrangement) }

@Test func aPointerThatPassesTheStripOnItsWayToAMenuOpensNothing() {
    var hover = NotchHover()
    func send(_ event: NotchHover.Event) -> Bool? {
        hover.receive(event, in: open, dwell: .asymmetric, at: 100)
        return hover.pendingTarget
    }
    expectNoDifference(send(.moved(to: CGPoint(x: 700, y: 880))), true)
    #expect(!hover.isOpen)
    expectNoDifference(send(.moved(to: .zero)), nil)
    _ = send(.dwelled(target: true))
    #expect(!hover.isOpen)
}

@Test func anOpenNotchForgivesAShortWayOutside() {
    var hover = NotchHover()
    [NotchHover.Event.moved(to: CGPoint(x: 700, y: 880)), .dwelled(target: true), .moved(to: .zero)].forEach { hover.receive($0, in: open, dwell: .asymmetric, at: 100) }
    expectNoDifference([hover.isOpen, hover.pendingTarget], [true, false])
    var returned = hover
    returned.receive(.moved(to: CGPoint(x: 700, y: 880)), in: open, dwell: .asymmetric, at: 101)
    expectNoDifference([returned.isOpen, returned.pendingTarget], [true, nil])
    hover.receive(.dwelled(target: false), in: open, dwell: .asymmetric, at: 101)
    #expect(!hover.isOpen)
}

@Test func aNotchOpenedByACallStaysUntilThePointerCameAndWent() {
    let (inside, outside) = (NotchHover.Event.moved(to: CGPoint(x: 700, y: 880)), NotchHover.Event.moved(to: .zero))
    #expect(notch(.opened, outside).isOpen)
    #expect(notch(.opened, outside, inside).isOpen)
    #expect(!notch(.opened, inside, outside).isOpen)
}

@Test func aNotchAPersonClosedStaysShutUntilThePointerLeftIt() {
    let (inside, outside) = (NotchHover.Event.moved(to: CGPoint(x: 700, y: 880)), NotchHover.Event.moved(to: .zero))
    #expect(!notch(inside, .closed, inside).isOpen)
    #expect(notch(inside, .closed, outside, inside).isOpen)
    #expect(notch(inside, .stopped, inside).isOpen)
}

@Test(arguments: [NotchHover.Event.opened, .clicked]) func aNotchOpenedAgainUnderThePointerStaysUntilThePointerLeaves(_ opening: NotchHover.Event) {
    let (inside, outside) = (NotchHover.Event.moved(to: CGPoint(x: 700, y: 880)), NotchHover.Event.moved(to: .zero))
    #expect(notch(inside, .closed, opening, inside).isOpen)
    #expect(!notch(inside, .closed, opening, inside, outside).isOpen)
}

@Test func aNotchThatOpensByClickIgnoresThePointer() {
    var hover = NotchHover()
    [NotchHover.Event.moved(to: CGPoint(x: 700, y: 880)), .clicked, .moved(to: .zero)].forEach { hover.receive($0, in: open, dwell: nil, at: 100) }
    #expect(hover.isOpen)
    #expect(!hover.acceptsPress(at: 100.1, after: .milliseconds(400)))
    hover.receive(.closed, in: open, dwell: nil, at: 101)
    #expect(!hover.isOpen)
}

@Test(
    arguments: [
        ([(.began, 0), (.changed, 20), (.changed, 20), (.changed, 40)], true, [nil, nil, true, nil]), ([(.began, -20), (.changed, -20)], true, [nil, false]),
        ([(.began, 20), (.changed, 20)], false, [nil, nil]), ([(.began, 20), (.ended, 0), (.changed, 20)], true, [nil, nil, nil])
    ] as [([(WheelEvent.Timing.Edge, CGFloat)], Bool, [Bool?])]) func aSwipeThatBeganOnTheStripTurnsTheNotchOnce(steps: [(WheelEvent.Timing.Edge, CGFloat)], isInside: Bool, turns: [Bool?])
{
    let phases: [WheelEvent.Timing.Edge: NSEvent.Phase] = [.began: .began, .changed: .changed, .ended: .ended, .cancelled: .cancelled]
    var swipe = NotchSwipe()
    let answers = steps.map { edge, delta in
        let event = WheelEvent(delta: CGVector(dx: 0, dy: delta), unit: .points, timing: .init(direct: phases[edge] ?? [], timestamp: 0))
        let step = swipe.next(on: event, isInside: isInside, distance: 30)
        swipe = step.state
        return step.opens
    }
    expectNoDifference(answers, turns)
}
