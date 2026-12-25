internal import Algorithms
internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

private func steps(_ events: [HoverIntentState.Event], dwell: HoverDwell) -> [HoverIntentState.Step] {
    Array(events.reductions(HoverIntentState().next(on: .pointerChanged(inside: false), dwell: dwell)) { step, event in step.state.next(on: event, dwell: dwell) }.dropFirst())
}

// --- [TESTS] ---------------------------------------------------------------------------

struct HoverAndRestTests {

    // --- [HOVER]

    @Test(
        arguments: [
            (1, 2, [1, nil, 2, nil], [nil, true, nil, false]), (0, 2, [nil, nil, 2, nil], [true, nil, nil, false]), (1, 0, [1, nil, nil, nil], [nil, true, false, nil]),
            (-1, -1, [nil, nil, nil, nil], [true, nil, false, nil])
        ] as [(Int, Int, [Int?], [Bool?])]) func hoverBeginsAndEndsEachAfterItsOwnDwell(enter: Int, exit: Int, delays: [Int?], changes: [Bool?])
    {
        let dwell = HoverDwell(enterDelay: .seconds(enter), exitDelay: .seconds(exit))
        let steps = steps([.pointerChanged(inside: true), .dwellCompleted(target: true), .pointerChanged(inside: false), .dwellCompleted(target: false)], dwell: dwell)
        expectNoDifference(steps.map(\.scheduleDelay), delays.map { delay in delay.map { seconds in Duration.seconds(seconds) } })
        expectNoDifference(steps.map(\.engagementChanged), changes)
    }

    @Test(
        arguments: [
            ([.pointerChanged(inside: true), .pointerChanged(inside: false), .dwellCompleted(target: true)], [nil, nil, nil]),
            ([.pointerChanged(inside: true), .dwellCompleted(target: true), .pointerChanged(inside: false), .pointerChanged(inside: true), .dwellCompleted(target: false)], [nil, true, nil, nil, nil]),
            ([.eligibilityChanged(allowed: false), .pointerChanged(inside: true), .dwellCompleted(target: true)], [nil, nil, nil]),
            ([.pointerChanged(inside: true), .dwellCompleted(target: true), .disappeared, .dwellCompleted(target: true)], [nil, true, false, nil]),
            (
                [.pointerChanged(inside: true), .dwellCompleted(target: true), .eligibilityChanged(allowed: false), .eligibilityChanged(allowed: true), .dwellCompleted(target: true)],
                [nil, true, false, nil, true]
            )
        ] as [([HoverIntentState.Event], [Bool?])]) func onlyTheDwellOfAPointerThatIsStillThereCounts(events: [HoverIntentState.Event], changes: [Bool?])
    { expectNoDifference(steps(events, dwell: HoverDwell(enterDelay: .seconds(1), exitDelay: .seconds(2))).map(\.engagementChanged), changes) }

    // --- [REST]

    @Test(
        arguments: [
            ([CGPoint(x: 11, y: 10), CGPoint(x: 12, y: 10), CGPoint(x: 13, y: 10), CGPoint(x: 13.5, y: 10)], [false, false, false, true]), ([CGPoint(x: 12.5, y: 12.5)], [true]),
            ([CGPoint(x: 14, y: 10), CGPoint(x: 10, y: 10)], [true, true]), ([CGPoint(x: CGFloat.nan, y: 10), CGPoint(x: 11, y: 10)], [false, false])
        ] as [([CGPoint], [Bool])]) func aRestingPointerCountsAgainOnceItIsFartherThanItsThreshold(points: [CGPoint], accepted: [Bool])
    {
        var rest = RestFilter(threshold: 3)
        rest.suppress(at: CGPoint(x: 10, y: 10))
        expectNoDifference(points.map { point in rest.accepts(point) }, accepted)
    }

    @Test func aRestThatWasResetOrHasNoPlaceHoldsNothingBack() {
        var (reset, nowhere) = (RestFilter(), RestFilter())
        reset.suppress(at: .zero)
        reset.reset()
        nowhere.suppress(at: CGPoint(x: CGFloat.nan, y: 0))
        expectNoDifference([reset.accepts(.zero), nowhere.accepts(.zero)], [true, true])
    }
}
