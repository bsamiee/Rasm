internal import Algorithms
internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import PropertyBased
internal import SwiftUI
internal import Testing

@testable internal import Interface

// --- [TESTS] ---------------------------------------------------------------------------

struct RadialStateTests {
    private func menu(_ count: Int = 8, metrics: RadialMenuStyle.Metrics = .standard, origin: CGPoint = .zero, pointer: CGPoint? = nil) -> RadialMenuSession<Int>.Tracking {
        .init((0..<count).map { RadialItem($0) }, style: .init(metrics: metrics, targeting: .sector), origin: origin, pointer: pointer)
    }

    // --- [PLACE]

    @Test(
        arguments: [
            (CGPoint(x: -500, y: 400), 1_000, .zero, CGPoint(x: -500, y: 400)), (CGPoint(x: -990, y: 10), 1_000, .zero, CGPoint(x: -900, y: 100)),
            (CGPoint(x: 0, y: 800), 1_000, CGSize(width: 300, height: 120), CGPoint(x: -150, y: 700)), (CGPoint(x: -990, y: 400), 150, .zero, CGPoint(x: -925, y: 400))
        ] as [(CGPoint, CGFloat, CGSize, CGPoint)]) func aMenuOpensUnderThePointerOrAsNearAsItFitsTheScreen(cursor: CGPoint, width: CGFloat, labels: CGSize, origin: CGPoint)
    { expectNoDifference(RadialMenuStyle.Metrics(outerRadius: 100).origin(for: cursor, in: CGRect(x: -1_000, y: 0, width: width, height: 800), fitting: labels), origin) }

    @Test(arguments: [(CGPoint(x: 70, y: 10), nil), (CGPoint(x: 10, y: 10), CGVector(dx: 60, dy: 0))] as [(CGPoint, CGVector?)]) func aMenuOpenedAwayFromThePointerFollowsItsMovementNotItsPlace(
        pointer: CGPoint, movement: CGVector?
    ) {
        let step = menu(origin: CGPoint(x: 110, y: 110), pointer: CGPoint(x: 10, y: 10)).moving(to: pointer, by: movement)
        expectNoDifference(step.selected?.id, 2)
        expectNoDifference(step.virtualPointer, CGPoint(x: 170, y: 110))
    }

    // --- [CHOICE]

    @Test(arguments: [
        ([0.0], false, RadialMenuSession<Int>.Tracking.Disposition.pending), ([0.0], true, .pending), ([60.0], false, .selected(2)), ([100.0], false, .selected(2)), ([60.0], true, .pending),
        ([60.0, 0], false, .cancelled), ([60.0, 0], true, .cancelled)
    ]) func releasingTheTriggerLatchesCommitsOrCancels(travel: [Double], requiresClick: Bool, expected: RadialMenuSession<Int>.Tracking.Disposition) {
        let style = RadialMenuStyle(metrics: .standard, targeting: .sector, commit: requiresClick ? .click : .release(latchWithoutTravel: true))
        let start = RadialMenuSession<Int>.Tracking((0..<8).map { RadialItem($0) }, style: style)
        var state = travel.reduce(start) { state, distance in state.moving(to: CGPoint(x: distance, y: 0)) }
        expectNoDifference(state.release(), expected)
    }

    @Test func rotationChangesTheDrawingAndSelectionTogether() {
        let metrics = RadialMenuStyle.Metrics(rings: [.init(count: 4, radii: 34...110, start: .degrees(-90))])
        let start = menu(4, metrics: metrics)
        let chosen = start.moving(to: CGPoint(x: 0, y: -60))
        expectNoDifference(chosen.selected?.id, 1)
        expectNoDifference(chosen.selected?.center, CGPoint(x: 0, y: -metrics.radius))
        expectNoDifference(start.moving(to: CGPoint(x: -60, y: 0)).selected?.id, 0)
    }

    @Test func oppositeFansKeepTheirOwnItemCountsAndRejectGaps() {
        let metrics = RadialMenuStyle.Metrics(rings: [
            .init(count: 2, radii: 20...60, start: .degrees(-90), sweep: .degrees(180)), .init(count: 3, radii: 80...120, start: .degrees(90), sweep: .degrees(-180))
        ])
        let state = menu(5, metrics: metrics)
        expectNoDifference(state.roots.map { $0.angle.rounded() }, [-45, 45, 60, 0, -60])
        expectNoDifference(state.moving(to: CGPoint(x: 30, y: -30)).selected?.id, 1)
        expectNoDifference(state.moving(to: CGPoint(x: 0, y: -100)).selected?.id, 3)
        #expect(state.moving(to: CGPoint(x: 0, y: -70)).selected == nil)
        #expect(state.moving(to: CGPoint(x: 0, y: 100)).selected == nil)
    }

    @Test func anExtraItemSharesTheLastBandWithoutCoveringTheFirst() {
        let metrics = RadialMenuStyle.Metrics(rings: [.init(count: 1, radii: 20...50), .init(count: 1, radii: 70...120)])
        let state = menu(3, metrics: metrics)
        expectNoDifference(state.roots.map(\.band), [20...50, 70...120, 70...120])
        expectNoDifference(state.moving(to: CGPoint(x: 0, y: 90)).selected?.id, 2)
    }

    @Test func aStickPointsInAbsoluteCoordinatesAndReturnsToTheCenter() {
        var state = menu(4)
        _ = state.receive(.stick(CGVector(dx: 0.8, dy: 0)))
        expectNoDifference(state.selected?.id, 1)
        _ = state.receive(.stick(CGVector(dx: -0.8, dy: 0)))
        expectNoDifference(state.selected?.id, 3)
        _ = state.receive(.stick(.zero))
        #expect(state.isCentered)
    }

    @Test func aPointerChoosesTheSlotAndRingItPointsAt() async {
        await propertyCheck(
            input: Gen.int(in: 1...16), Gen.int(in: 0...15), Gen.int(in: 0...4), Gen.double(in: -0.2...0.2),
            perform: { count, position, ring, lean in
                let slot = position % count
                let turn = (Double(slot) + lean) * 2 * Double.pi / Double(count)
                let distance = 34 + 44 * (Double(ring) + 0.5)
                let pointer = CGPoint(x: distance * sin(turn), y: -distance * cos(turn))
                let step = menu(count).moving(to: pointer)
                expectNoDifference(step.selected?.id, slot)
                expectNoDifference(step.ringIndex, ring)
            }, sourceLocation: #Testing::sourceLocation)
    }

    @Test func aChoiceStandsOnTheWayBackUntilTheMiddleCancelsIt() {
        let metrics = RadialMenuStyle.Metrics(innerRadius: 30, commitRadius: 40, cancelRadius: 10, ringStepWidth: 50)
        let states = [25, 45, 100, 45, 25, 5, 25, 45].reductions(menu(metrics: metrics)) { state, distance in state.moving(to: CGPoint(x: distance, y: 0)) }.dropFirst()
        expectNoDifference(states.map { $0.selected?.id }, [nil, 2, 2, 2, 2, nil, nil, 2])
        expectNoDifference(states.map(\.ringIndex), [0, 0, 1, 1, 1, 0, 0, 0])
        expectNoDifference(states.map(\.isCancelled), [false, false, false, false, false, true, true, false])
    }

    @Test(arguments: [(CGPoint(x: 40, y: 30), 0, 1), (CGPoint(x: -1, y: 50), 3, 0)]) func aPointerThatCrossesTheMiddleChoosesAnew(pointer: CGPoint, slot: Int, ring: Int) {
        let outer = menu(5).moving(to: CGPoint(x: 0, y: -120))
        let crossed = outer.moving(to: pointer)
        expectNoDifference(crossed.selected?.id, slot)
        expectNoDifference(crossed.ringIndex, ring)
    }

    @Test func anInvalidSampleDoesNotMoveTheSelectionOrCorruptTheNextMovement() {
        let right = menu().moving(to: CGPoint(x: 70, y: 0))
        let unchanged = right.moving(to: CGPoint(x: CGFloat.nan, y: 0))
        expectNoDifference(unchanged, right)
        #expect(unchanged.moving(to: .zero).isCancelled)
    }

    // --- [STORAGE]

    @Test func metricsStoredInPartTakeTheDefaultsForTheRest() throws {
        expectNoDifference(try JSONDecoder().decode(RadialMenuStyle.Metrics.self, from: Data(#"{"outerRadius":140}"#.utf8)), RadialMenuStyle.Metrics(outerRadius: 140))
    }

    // --- [ARROWS]

    @Test(
        arguments: [
            (180, 90, false, 90), (180, 270, false, 270), (270, 90, false, 180), (0, 0, false, 0), (90, 0, false, 45), (90, 270, true, nil), (180, 0, true, nil), (nil, 270, true, 270),
            (nil, 180, false, 180)
        ] as [(Double?, Double, Bool, Double?)]) func anArrowMovesTheSelectionToWhereItPoints(from: Double?, heading: Double, hasCenter: Bool, to: Double?)
    {
        let state = RadialMenuSession<Int>.Tracking((0..<8).map { [0, 1, 2, 4, 6].contains($0) ? RadialItem($0) : nil }, style: .init(metrics: .standard))
        let start = from.flatMap { state.selecting(Int($0 / 45)) } ?? state
        let next = start.stepping(toward: heading, hasCenter: hasCenter)
        expectNoDifference(next.selected?.angle, to)
    }

    @Test func anArrowComesToRestBetweenTwoSlotsAtOneDistance() throws {
        let steps = sequence(first: try #require(menu(7).selecting(3))) { $0.stepping(toward: 180) }
        expectNoDifference(steps.prefix(4).map { $0.selected?.id }, [3, 3, 3, 3])
    }

    // --- [MAGNIFICATION]

    @Test(arguments: [(Double.greatestFiniteMagnitude, 5), (.infinity, 0), (.nan, 0)]) func aFinitePinchCanOverflowItsStepQuotient(scale: Double, expected: Int) {
        let state = menu(metrics: .init(magnifyStepThreshold: 0.01)).magnifying(to: scale, maxSteps: 5)
        expectNoDifference(state.ringIndex, expected)
    }

    @Test(
        arguments: [
            (.max / 4, [0x1p61, 0x1p61], [.max / 4, .max / 4]), (.max / 4, [0x1p61, .nan], [.max / 4, .max / 4]), (.max / 4, [.greatestFiniteMagnitude], [.max / 4]),
            (.max, [-.greatestFiniteMagnitude, .greatestFiniteMagnitude, -.greatestFiniteMagnitude], [0, .max, 0])
        ] as [(Int, [Double], [Int])]) func aMagnificationStopsAtTheLastRingAndCountsAScaleOnce(rings: Int, scales: [Double], reached: [Int])
    {
        let metrics = RadialMenuStyle.Metrics(magnifyStepThreshold: 1)
        let states = scales.reductions(menu(metrics: metrics)) { state, scale in state.magnifying(to: scale, maxSteps: rings) }
        expectNoDifference(states.dropFirst().map(\.ringIndex), reached)
    }
}
