internal import Algorithms
internal import AppKit
internal import CustomDump
internal import Foundation
internal import Pointer
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private let strip = CGRect(x: 600, y: 860, width: 200, height: 40)
private let open = CGRect(x: 500, y: 700, width: 400, height: 200)
private let inside = NotchHover.Event.moved(to: CGPoint(x: 700, y: 880))
private let outside = NotchHover.Event.moved(to: .zero)

private func notch(_ events: NotchHover.Event..., in region: CGRect = open, dwell: HoverDwell? = .immediate) -> NotchHover {
    events.reduce(into: NotchHover()) { notch, event in notch.receive(event, in: [region], dwell: dwell, at: 100) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct NotchHoverTests {
    @Test(arguments: [(700, 900, true), (600, 860, true), (800, 900, true), (700, 900.5, false), (599, 880, false)] as [(CGFloat, CGFloat, Bool)]) func aPointerAgainstTheTopOfTheScreenOpensTheNotch(
        x: CGFloat, y: CGFloat, opens: Bool
    ) { #expect(notch(.moved(to: CGPoint(x: x, y: y)), in: strip).isOpen == opens) }

    @Test func aNotchThatShrinksUnderARestingPointerStaysUntilThePointerMoves() {
        var hover = notch(.moved(to: CGPoint(x: 700, y: 720)))
        let smaller = CGRect(x: 500, y: 800, width: 400, height: 100)
        hover.receive(.regionChanged(under: CGPoint(x: 700, y: 720)), in: [smaller], dwell: .immediate, at: 101)
        #expect(hover.isOpen)
        hover.receive(.moved(to: CGPoint(x: 701, y: 720)), in: [smaller], dwell: .immediate, at: 101)
        #expect(!hover.isOpen)
    }

    @Test func aNotchThatGrowsUnderARestingPointerOpens() { #expect(notch(.regionChanged(under: CGPoint(x: 520, y: 720))).isOpen) }

    @Test func aPopoverOfTheNotchKeepsItOpenAndOpensNoClosedOne() {
        let popover = NotchHover.Event.moved(to: CGPoint(x: 700, y: 400), isOverOwnWindow: true)
        #expect(notch(inside, popover).isOpen)
        #expect(!notch(popover).isOpen)
    }

    @Test func theLastHoldDecidesWhereThePointerIsByThen() {
        let (first, second) = (UUID(), UUID())
        #expect(notch(inside, .held(first), .held(second), outside, .released(first)).isOpen)
        #expect(!notch(inside, .held(first), .held(second), outside, .released(first), .released(second)).isOpen)
        #expect(notch(outside, .held(first), inside, .released(first)).isOpen)
    }

    @Test(arguments: [(100.1, false), (100.39, false), (100.5, true)] as [(TimeInterval, Bool)]) func aPressMeantForTheStripReachesNothingThatJustGrewUnderIt(time: TimeInterval, isTaken: Bool) {
        let hold = NotchHover.Event.held(UUID())
        #expect(notch(inside).acceptsPress(at: time, after: .milliseconds(400)) == isTaken)
        #expect(notch(inside, hold).acceptsPress(at: time, after: .milliseconds(400)) == isTaken)
        #expect(notch(hold, inside).acceptsPress(at: time, after: .milliseconds(400)))
        #expect(notch(.opened).acceptsPress(at: time, after: .milliseconds(400)))
    }

    @Test func aPointerThatPassesTheStripOnItsWayToAMenuOpensNothing() {
        let states = [inside, outside, .dwelled(target: true)].reductions(into: NotchHover()) { hover, event in hover.receive(event, in: [open], dwell: .asymmetric, at: 100) }
        expectNoDifference(states.dropFirst().map(\.pending?.target), [true, nil, nil])
        #expect(!states.contains { $0.isOpen })
    }

    @Test func anOpenNotchForgivesAShortWayOutside() {
        var hover = notch(inside, .dwelled(target: true), outside, dwell: .asymmetric)
        expectNoDifference([hover.isOpen, hover.pending?.target], [true, false])
        var returned = hover
        returned.receive(inside, in: [open], dwell: .asymmetric, at: 101)
        expectNoDifference([returned.isOpen, returned.pending?.target], [true, nil])
        hover.receive(.dwelled(target: false), in: [open], dwell: .asymmetric, at: 101)
        #expect(!hover.isOpen)
    }

    @Test func aNotchOpenedByACallStaysUntilThePointerCameAndWent() {
        #expect(notch(.opened, outside).isOpen)
        #expect(notch(.opened, outside, inside).isOpen)
        #expect(!notch(.opened, inside, outside).isOpen)
    }

    @Test func aNotchAPersonClosedStaysShutUntilThePointerLeftIt() {
        #expect(!notch(inside, .closed, inside).isOpen)
        #expect(notch(inside, .closed, outside, inside).isOpen)
        #expect(notch(inside, .stopped, inside).isOpen)
    }

    @Test(arguments: [NotchHover.Event.opened, .clicked]) func aNotchOpenedAgainUnderThePointerStaysUntilThePointerLeaves(_ opening: NotchHover.Event) {
        #expect(notch(inside, .closed, opening, inside).isOpen)
        #expect(!notch(inside, .closed, opening, inside, outside).isOpen)
    }

    @Test func aNotchThatOpensByClickIgnoresThePointer() {
        var hover = notch(inside, .clicked, outside, dwell: nil)
        #expect(hover.isOpen)
        #expect(!hover.acceptsPress(at: 100.1, after: .milliseconds(400)))
        hover.receive(.closed, in: [open], dwell: nil, at: 101)
        #expect(!hover.isOpen)
    }

    @Test(
        arguments: [
            ([(.began, 0), (.changed, 20), (.changed, 20), (.changed, 40)], true, [nil, nil, true, nil]), ([(.began, -20), (.changed, -20)], true, [nil, false]),
            ([(.began, 20), (.changed, 20)], false, [nil, nil]), ([(.began, 20), (.ended, 0), (.changed, 20)], true, [nil, nil, nil]), ([(.began, 20), (.ended, 10)], true, [nil, true]),
            ([(.began, 20), (.cancelled, 10), (.changed, 20)], true, [nil, nil, nil])
        ] as [([(NSEvent.Phase, CGFloat)], Bool, [Bool?])]) func aSwipeThatBeganOnTheStripTurnsTheNotchOnce(steps: [(NSEvent.Phase, CGFloat)], isInside: Bool, turns: [Bool?])
    {
        let answers = steps.reductions((state: NotchSwipe(), opens: Bool?.none)) { previous, sample in
            let event = WheelEvent(delta: CGVector(dx: 0, dy: sample.1), unit: .points, timing: .init(direct: sample.0, timestamp: .zero))
            return previous.state.next(on: event, isInside: isInside, distance: 30)
        }
        expectNoDifference(answers.dropFirst().map(\.opens), turns)
    }
}
