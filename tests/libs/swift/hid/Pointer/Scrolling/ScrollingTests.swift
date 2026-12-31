internal import CustomDump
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
        expectNoDifference(try WheelSubdivision(nativePerTurn: native, countsPerTurn: counts, delivery: delivery).suggestion(near: distance, multipleOf: 10), increment)
    }

    @Test func groupedCountsCarryTheirSignedRemainder() throws {
        let wheel = try WheelSubdivision(nativePerTurn: 3, countsPerTurn: 20, delivery: .wholeSteps)
        let forward = wheel.receiving(7)
        let back = forward.subdivision.receiving(-1)
        expectNoDifference([forward.steps, back.steps, back.subdivision.receiving(-6).steps], [1, 0, -1])
    }
}
