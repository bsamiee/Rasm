internal import Algorithms
internal import CustomDump
internal import Testing

@testable internal import Interface

// --- [FIXTURES] ------------------------------------------------------------------------

enum HoverStep {
    case inside
    case outside
    case refused
    case dwelled(Bool)
}

private func states(_ steps: [HoverStep], dwell: HoverDwell) -> [HoverIntentState] {
    Array(
        steps.reductions(into: HoverIntentState()) { hover, step in
            switch step {
            case .inside: hover.move(inside: true, dwell: dwell)
            case .outside: hover.move(inside: false, dwell: dwell)
            case .refused: hover.move(inside: false, dwell: .immediate)
            case .dwelled(let target): hover.complete(target)
            }
        }.dropFirst())
}

// --- [TESTS] ---------------------------------------------------------------------------

struct HoverAndRestTests {
    @Test(
        arguments: [
            (1, 2, [1, nil, 2, nil], [false, true, true, false]), (0, 2, [nil, nil, 2, nil], [true, true, true, false]), (1, 0, [1, nil, nil, nil], [false, true, false, false]),
            (-1, -1, [nil, nil, nil, nil], [true, true, false, false])
        ] as [(Int, Int, [Int?], [Bool])]) func hoverBeginsAndEndsEachAfterItsOwnDwell(enter: Int, exit: Int, delays: [Int?], engaged: [Bool])
    {
        let states = states([.inside, .dwelled(true), .outside, .dwelled(false)], dwell: HoverDwell(enterDelay: .seconds(enter), exitDelay: .seconds(exit)))
        expectNoDifference(states.map(\.pending?.delay), delays.map { delay in delay.map { seconds in Duration.seconds(seconds) } })
        expectNoDifference(states.map(\.isEngaged), engaged)
    }

    @Test(
        arguments: [
            ([.inside, .outside, .dwelled(true)], [false, false, false]), ([.inside, .dwelled(true), .outside, .inside, .dwelled(false)], [false, true, true, true, true]),
            ([.refused, .dwelled(true)], [false, false]), ([.inside, .dwelled(true), .refused, .dwelled(true)], [false, true, false, false]),
            ([.inside, .dwelled(true), .refused, .inside, .dwelled(true)], [false, true, false, false, true])
        ] as [([HoverStep], [Bool])]) func onlyTheDwellOfAPointerThatIsStillThereCounts(steps: [HoverStep], engaged: [Bool])
    { expectNoDifference(states(steps, dwell: HoverDwell(enterDelay: .seconds(1), exitDelay: .seconds(2))).map(\.isEngaged), engaged) }
}
