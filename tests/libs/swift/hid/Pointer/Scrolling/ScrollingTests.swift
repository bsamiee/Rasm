internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import TestSupport
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let wheel = Result { () throws(PointerError) in try WheelTransfer(.parametric(ParametricCurve(linear: 1)), resolution: 9, reportRate: 67) }

private let runs: [(gaps: [Int], counts: [Double], entries: Int)] = [
    ([150], [1, 1], 2), ([150, 151], [1, 1, 1], 1), (Array(repeating: 20, count: 9), Array(repeating: 1, count: 10), 8), (Array(repeating: 20, count: 9), Array(repeating: 1, count: 9) + [-1], 1)
]

private let suggestions: [(native: Int, counts: Int, delivery: WheelSubdivision.Delivery, distance: Double, increment: Double)] = [
    (1, 15, .eachCount, 25, 30), (18, 120, .eachCount, 2_000 / 3, 660), (18, 120, .wholeSteps, 2_000 / 3, 670)
]

private func received(_ counts: [Double], after gaps: [Int]) throws -> (history: WheelHistory, output: WheelHistory.Output) {
    let transfer = try wheel.get()
    let first = try WheelHistory().receiving(counts[0], elapsed: nil, curve: transfer)
    return try zip(counts.dropFirst(), gaps).reduce(first) { state, report in try state.history.receiving(report.0, elapsed: .milliseconds(report.1), curve: transfer) }
}

// --- [TESTS] ---------------------------------------------------------------------------

struct ScrollingTests {
    @Test func aModifierConvertsMotionAndPreservesUnselectedMovement() {
        let conversion = ScrollSession.Conversion(modifiers: .maskControl, scale: SIMD2(-2, 3))
        expectNoDifference(conversion.displacement(SIMD2(2, 3), flags: .maskShift), nil)
        expectNoDifference(conversion.displacement(SIMD2(2, 3), flags: [.maskControl, .maskShift]), SIMD3(-4, -9, 0))
    }

    @Test func onlyRecentMotionCrossesTheThresholdAndTheDirectionLockExpires() {
        let conversion = ScrollSession.Conversion(modifiers: [], threshold: 4, recent: .milliseconds(10), directionLock: 2, release: .milliseconds(100))
        var window = ScrollSession.Window(capacity: 8)
        expectNoDifference(window.receive(SIMD3(3, 0, 0), using: conversion, at: .zero), .zero)
        expectNoDifference(window.receive(SIMD3(3, 0, 0), using: conversion, at: .milliseconds(12)), .zero)
        expectNoDifference(window.receive(SIMD3(2, 1, 0), using: conversion, at: .milliseconds(15)), SIMD3(5, 0, 0))
        expectNoDifference(window.receive(SIMD3(1, 6, 0), using: conversion, at: .milliseconds(20)), .zero)
        expectNoDifference(window.receive(SIMD3(0, 5, 0), using: conversion, at: .milliseconds(35)), SIMD3(0, 5, 0))
    }

    @Test func aWheelCanKeepMoreThanEightReportsAndChangeItsOnset() throws {
        let curve = try wheel.get().curve
        let transfer = try WheelTransfer(curve, resolution: 100, reportRate: 100, timing: .init(gap: .milliseconds(50), capacity: 12))
        expectNoDifference(try transfer.reading(at: 19).steady.entryCount, 1)
        expectNoDifference(try transfer.reading(at: 100).steady.entryCount, 12)
    }

    // --- [HISTORY]

    @Test(arguments: runs) func aWindowEndsAtItsGapItsCapacityOrAReversal(gaps: [Int], counts: [Double], entries: Int) throws {
        expectNoDifference(try received(counts, after: gaps).output.entryCount, entries)
    }

    @Test(arguments: [(100, 5), (99, 6)]) func aSteadyWindowSpansHalfASecond(gap: Int, entries: Int) throws {
        let steady = try WheelHistory(steadyGap: .milliseconds(gap)).receiving(1, elapsed: .milliseconds(gap), curve: wheel.get())
        expectNoDifference(steady.output.entryCount, entries)
    }

    @Test func aReversalWritesTheFieldsOfItsOwnCount() throws {
        let output = try received([1, -1], after: [20]).output
        expectNoDifference(output.input, 80_069 / 65_536)
        let fields = try output.fields(pointsPerLine: 10, minimumLines: 0)
        let written: [Double] = [fields.fractional, Double(fields.whole), Double(fields.points), fields.travel]
        let expected: [Double] = [-69_909.0 / 65_536, -1, -11, -699_090.0 / 65_536]
        expectNoDifference(written, expected)
    }

    @Test func aMomentumRateScalesItsInputWithoutScalingALinearResponse() throws {
        let plain = try WheelHistory().receiving(1, elapsed: nil, curve: wheel.get()).output
        let momentum = try WheelHistory().receiving(1, elapsed: nil, curve: wheel.get(), momentumRates: (dispatch: 120, systemDefault: 60)).output
        #expect(abs(momentum.lines - plain.lines) < 1e-12)
        let (scaled, input) = (try #require(momentum.input), try #require(plain.input))
        #expect(abs(scaled - 2 * input) < 1e-12)
    }

    @Test func aZeroCountLeavesTheWindowUntouched() throws {
        let before = try received([1, 1], after: [20])
        let (history, output) = try before.history.receiving(0, elapsed: .milliseconds(20), curve: wheel.get())
        expectNoDifference(history, before.history)
        expectNoDifference([output.input, output.lines], [nil, 0])
        #expect(throws: PointerError.missingInterval) { try before.history.receiving(1, elapsed: nil, curve: wheel.get()) }
    }

    // --- [SMOOTHING]

    @Test(arguments: [(-1, 0.0), (80, 21), (160, 24), (200, 24)]) func aSmoothedImpulseArrivesWholeAtItsEnd(milliseconds: Int, points: Double) throws {
        let smoothing = try WheelSmoothing(duration: .milliseconds(160), easing: 3)
        #expect(abs(24 * smoothing.fraction(at: .milliseconds(milliseconds)) - points) < 1e-12)
    }

    // --- [SUBDIVISION]

    @Test(arguments: suggestions) func aSuggestedDistanceDividesIntoItsIncrements(native: Int, counts: Int, delivery: WheelSubdivision.Delivery, distance: Double, increment: Double) throws {
        expectNoDifference(try WheelSubdivision(stepsPerTurn: native, countsPerTurn: counts, delivery: delivery).suggestion(near: distance, multipleOf: 10), increment)
    }

    @Test func groupedCountsCarryTheirSignedRemainder() throws {
        let wheel = try WheelSubdivision(stepsPerTurn: 3, countsPerTurn: 20, delivery: .wholeSteps)
        let forward = wheel.dividing(7)
        let back = forward.subdivision.dividing(-1)
        expectNoDifference([forward.steps, back.steps, back.subdivision.dividing(-6).steps], [1, 0, -1])
    }

    // --- [SYNTHESIS]

    @Test func aGlideTravelsItsSpeedTimesItsTimeConstant() throws {
        var synthesis = try ScrollSynthesis(capacity: 4)
        try synthesis.beginMomentum(velocity: SIMD3(0, 1_000, -500), at: .zero, timeConstant: .milliseconds(200))
        let first = try synthesis.advance(to: .milliseconds(200))
        expectNoDifference(first, SIMD3(0, 126, -63))
        let rest = try synthesis.advance(to: .seconds(20))
        expectNoDifference(first &+ rest, SIMD3(0, 200, -100))
        #expect(synthesis.isIdle)
        #expect(abs(try ScrollSynthesis.momentumShare(at: .milliseconds(200), timeConstant: .milliseconds(200)) - 0.367_879_441) < 1e-9)
        let decay = try ScrollSynthesis.timeConstant(slowingFrom: 4, to: 1, over: .seconds(1))
        let seconds = decay / Duration.seconds(1)
        #expect(abs(seconds * log(4.0) - 1) < 1e-9)
    }

    @Test func aSmoothedStepArrivesWholeAndACancelDropsTheRest() throws {
        var synthesis = try ScrollSynthesis(capacity: 1)
        let smoothing = try WheelSmoothing(duration: .milliseconds(100), easing: 1)
        try synthesis.receive(points: SIMD3(0, 30, 0), at: .zero, smoothing: smoothing)
        #expect(throws: PointerError.capacity(1)) { try synthesis.receive(points: SIMD3(0, 30, 0), at: .milliseconds(50), smoothing: smoothing) }
        expectNoDifference(try synthesis.advance(to: .milliseconds(50)), SIMD3(0, 15, 0))
        expectNoDifference(try synthesis.advance(to: .milliseconds(100)), SIMD3(0, 15, 0))
        try synthesis.receive(points: SIMD3(0, 30, 0), at: .milliseconds(100), smoothing: smoothing)
        synthesis.cancel()
        #expect(synthesis.isIdle)
    }

    @Test func fractionsOfAPointAddUpWithoutDrift() throws {
        var synthesis = try ScrollSynthesis(capacity: 1)
        let moved = try (0..<1_000).reduce(Int64.zero) { total, step in
            try synthesis.receive(points: SIMD3(0, 0.1, 0), at: .milliseconds(step))
            return try total + synthesis.advance(to: .milliseconds(step)).y
        }
        expectNoDifference(moved, 100)
        #expect(synthesis.isIdle)
    }

    @Test func anEndedStepMakesRoomWithoutLosingItsDistance() throws {
        var synthesis = try ScrollSynthesis(capacity: 1)
        let smoothing = try WheelSmoothing(duration: .milliseconds(100), easing: 1)
        try synthesis.receive(points: SIMD3(0, 10, 0), at: .zero, smoothing: smoothing)
        try synthesis.receive(points: SIMD3(0, 10, 0), at: .milliseconds(100), smoothing: smoothing)
        expectNoDifference(try synthesis.advance(to: .milliseconds(200)), SIMD3(0, 20, 0))
    }

    @Test func anEarlierTimeOrADistanceBeyondAnIntegerIsRefused() throws {
        var synthesis = try ScrollSynthesis(capacity: 1)
        expectNoDifference(try synthesis.advance(to: .milliseconds(50)), .zero)
        #expect(throws: PointerError.reversedInterval(.milliseconds(-10))) { try synthesis.advance(to: .milliseconds(40)) }
        try synthesis.receive(points: SIMD3(1e30, 0, 0), at: .milliseconds(60))
        #expect(throws: PointerError.unrepresentable(1e30)) { try synthesis.advance(to: .milliseconds(60)) }
    }

    // --- [MOTION]

    @Test func finePacketsShareTheDistanceOfTheirStepUntilAReversal() throws {
        let response = try WheelMotion.Response.system(wheel.get(), pointsPerLine: 10, minimumLines: 0.1)
        var (whole, fine) = (
            try WheelMotion(.init(stepsPerTurn: 1, countsPerTurn: 8, delivery: .wholeSteps), response), try WheelMotion(.init(stepsPerTurn: 1, countsPerTurn: 8, delivery: .eachCount), response)
        )
        let step = try whole.receive(8, elapsed: nil)
        let packets = try (0..<8).map { index in try fine.receive(1, elapsed: index == 0 ? nil : .milliseconds(10)) }
        expectNoDifference(packets.map(\.steps), Array(repeating: 0.125, count: 8))
        let distance = packets.lazy.map(\.points).reduce(Double.zero, +)
        let difference = distance - step.points
        #expect(difference.magnitude < 1e-9)
        let back = try fine.receive(-1, elapsed: .milliseconds(10))
        expectNoDifference([back.steps, back.points.sign == .minus ? -1 : 1], [-0.125, -1])
    }

    @Test func aCurveAnswersAtItsReferenceUntilATurnHasASpeed() throws {
        let steps = try WheelSubdivision(stepsPerTurn: 1, countsPerTurn: 1, delivery: .eachCount)
        var motion = try WheelMotion(steps, .curve(ParametricCurve(linear: 2, parabolic: 1), reference: 2))
        expectNoDifference(try [nil, Duration.milliseconds(250)].map { elapsed in try motion.receive(1, elapsed: elapsed).points }, [4, 6])
    }

    // --- [SESSION]

    @Test func aWheelTurnIsPostedAsOneGestureThatEndsOnceItsWindowPasses() throws {
        let (posted, paused) = (Recorded<[Int64]>(), Recorded<Bool>())
        let session = try ScrollSession(capacity: 4) { event in posted.append([CGEventField.scrollWheelEventPointDeltaAxis1, .scrollWheelEventScrollPhase].map(event.getIntegerValueField)) }
        let steps = try WheelSubdivision(stepsPerTurn: 1, countsPerTurn: 1, delivery: .wholeSteps)
        let motion = try WheelMotion(steps, .curve(ParametricCurve(linear: 10), reference: 1))
        try session.configure([.vertical: .init(motion: motion, direction: .reversed)])
        try session.attach { isPaused in paused.append(isPaused) }
        let movement = try #require(try session.receive(2, along: .vertical, at: .seconds(1)))
        expectNoDifference([movement.steps, movement.points], [2, 20])
        expectNoDifference(try session.receive(1, along: .horizontal, at: .seconds(1))?.steps, nil)
        try session.scroll(movement.points, along: .vertical, at: .seconds(1))
        try session.advance(to: .milliseconds(1_100))
        try session.advance(to: .milliseconds(1_150))
        let wheels = posted.elements.filter { fields in fields[1] != 0 }
        expectNoDifference(wheels, [[20, Int64(CGScrollPhase.began.rawValue)], [0, Int64(CGScrollPhase.ended.rawValue)]])
        expectNoDifference(paused.elements.last, true)
    }
}
