internal import Algorithms
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Interface
internal import PropertyBased
internal import Testing

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialStateTests {

    // --- [PLACE]

    @Test(
        arguments: [
            (CGPoint(x: -500, y: 400), 1_000, .zero, CGPoint(x: -500, y: 400)), (CGPoint(x: -990, y: 10), 1_000, .zero, CGPoint(x: -900, y: 100)),
            (CGPoint(x: 0, y: 800), 1_000, CGSize(width: 300, height: 120), CGPoint(x: -150, y: 700)), (CGPoint(x: -990, y: 400), 150, .zero, CGPoint(x: -925, y: 400))
        ] as [(CGPoint, CGFloat, CGSize, CGPoint)]) func aMenuOpensUnderThePointerOrAsNearAsItFitsTheScreen(cursor: CGPoint, width: CGFloat, labels: CGSize, origin: CGPoint)
    { expectNoDifference(RadialMetrics(outerRadius: 100).origin(for: cursor, in: CGRect(x: -1_000, y: 0, width: width, height: 800), fitting: labels), origin) }

    @Test(arguments: [(CGPoint(x: 70, y: 10), nil), (CGPoint(x: 10, y: 10), CGVector(dx: 60, dy: 0))] as [(CGPoint, CGVector?)]) func aMenuOpenedAwayFromThePointerFollowsItsMovementNotItsPlace(
        pointer: CGPoint, movement: CGVector?
    ) {
        let step = RadialState(origin: CGPoint(x: 110, y: 110), slotCount: 8, pointer: CGPoint(x: 10, y: 10)).moving(to: pointer, by: movement)
        expectNoDifference(step.outcome, .slot(index: 2, ring: 0))
        expectNoDifference(step.state.virtualPointer, CGPoint(x: 170, y: 110))
    }

    // --- [CHOICE]

    @Test(arguments: [
        ([0.0], false, RadialState.Release.latched), ([0.0], true, .latched), ([60.0], false, .slot(index: 2, ring: 0)), ([100.0], false, .slot(index: 2, ring: 1)), ([60.0], true, .latched),
        ([60.0, 0], false, .cancelled), ([60.0, 0], true, .cancelled)
    ]) func releasingTheTriggerLatchesCommitsOrCancels(travel: [Double], requiresClick: Bool, expected: RadialState.Release) {
        let state = travel.reduce(RadialState(origin: .zero)) { state, distance in state.moving(to: CGPoint(x: distance, y: 0)).state }
        expectNoDifference(state.release(acceptingOnClick: requiresClick), expected)
    }

    @Test func aPointerChoosesTheSlotAndRingItPointsAt() async {
        await propertyCheck(
            input: Gen.int(in: 1...16), Gen.int(in: 0...15), Gen.int(in: 0...4), Gen.double(in: -0.2...0.2),
            perform: { count, position, ring, lean in
                let slot = position % count
                let turn = (Double(slot) + lean) * 2 * Double.pi / Double(count)
                let distance = 34 + 44 * (Double(ring) + 0.5)
                let pointer = CGPoint(x: distance * sin(turn), y: -distance * cos(turn))
                let step = RadialState(origin: .zero, slotCount: count).moving(to: pointer, metrics: RadialMetrics(innerRadius: 34, ringStepWidth: 44))
                expectNoDifference(step.outcome, .slot(index: slot, ring: ring))
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aChoiceStandsOnTheWayBackUntilTheMiddleCancelsIt() {
        let metrics = RadialMetrics(innerRadius: 30, commitRadius: 40, cancelRadius: 10, ringStepWidth: 50)
        var state = RadialState(origin: .zero)
        let outcomes = [25, 45, 100, 45, 25, 5, 25, 45].map { distance in
            let step = state.moving(to: CGPoint(x: distance, y: 0), metrics: metrics)
            state = step.state
            return step.outcome
        }
        expectNoDifference(outcomes, [.center, .slot(index: 2, ring: 0), .slot(index: 2, ring: 1), .resumeCurrent, .resumeCurrent, .cancelled, .cancelled, .slot(index: 2, ring: 0)])
    }

    @Test(arguments: [(CGPoint(x: 40, y: 30), 0, 1), (CGPoint(x: -1, y: 50), 3, 0)]) func aPointerThatCrossesTheMiddleChoosesAnew(pointer: CGPoint, slot: Int, ring: Int) {
        let outer = RadialState(origin: .zero, slotCount: 5).moving(to: CGPoint(x: 0, y: -120)).state
        let crossed = outer.moving(to: pointer).state
        expectNoDifference(crossed.currentSlot, slot)
        expectNoDifference(crossed.ringIndex, ring)
    }

    // --- [STORAGE]

    @Test func metricsStoredInPartTakeTheDefaultsForTheRest() throws {
        expectNoDifference(try JSONDecoder().decode(RadialMetrics.self, from: Data(#"{"outerRadius":140}"#.utf8)), RadialMetrics(outerRadius: 140))
    }

    // --- [ARROWS]

    @Test(
        arguments: [
            (180, 90, false, 90), (180, 270, false, 270), (270, 90, false, 180), (0, 0, false, 0), (90, 0, false, 45), (90, 270, true, nil), (180, 0, true, nil), (nil, 270, true, 270),
            (nil, 180, false, 180)
        ] as [(Double?, Double, Bool, Double?)]) func anArrowMovesTheSelectionToWhereItPoints(from: Double?, heading: Double, hasCenter: Bool, to: Double?)
    {
        let state = RadialState(origin: .zero, slotCount: 8, currentSlot: from.map { Int($0 / 45) })
        let next = state.stepping(toward: heading, hasCenter: hasCenter, eligibleSlots: [0, 1, 2, 4, 6])
        expectNoDifference(next.currentSlot.map { Double($0) * 45 }, to)
    }

    @Test func anArrowComesToRestBetweenTwoSlotsAtOneDistance() {
        let steps = sequence(first: RadialState(origin: .zero, slotCount: 7, currentSlot: 3)) { $0.stepping(toward: 180) }
        expectNoDifference(steps.prefix(4).map(\.currentSlot), [3, 3, 3, 3])
    }

    // --- [MAGNIFICATION]

    @Test(arguments: [(Double.greatestFiniteMagnitude, 5), (.infinity, 0), (.nan, 0)]) func aFinitePinchCanOverflowItsStepQuotient(scale: Double, expected: Int) {
        let state = RadialState(origin: .zero).magnifying(to: scale, maxRings: 5, metrics: RadialMetrics(magnifyStepThreshold: 0.01))
        expectNoDifference(state.ringIndex, expected)
    }

    @Test(
        arguments: [
            (.max / 4, [0x1p61, 0x1p61], [.max / 4, .max / 4]), (.max / 4, [0x1p61, .nan], [.max / 4, .max / 4]), (.max / 4, [.greatestFiniteMagnitude], [.max / 4]),
            (.max, [-.greatestFiniteMagnitude, .greatestFiniteMagnitude, -.greatestFiniteMagnitude], [0, .max, 0])
        ] as [(Int, [Double], [Int])]) func aMagnificationStopsAtTheLastRingAndCountsAScaleOnce(rings: Int, scales: [Double], reached: [Int])
    {
        let metrics = RadialMetrics(magnifyStepThreshold: 1)
        let states = scales.reductions(RadialState(origin: .zero, slotCount: 8)) { state, scale in state.magnifying(to: scale, maxRings: rings, metrics: metrics) }
        expectNoDifference(states.dropFirst().map(\.ringIndex), reached)
    }
}
