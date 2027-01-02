internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let intervals: [(elapsed: Duration?, rate: Double?, multiplier: Double, points: Double)] = [
    (.milliseconds(20), 100, 1, 8 * 96 / 67), (.zero, 100, 1, 16 * 96 / 67), (nil, nil, 1, 16 * 96 / 67), (nil, 100, 1.5, 24 * 96 / 67)
]

private let malformedTables: [(bytes: [UInt8], offset: Int, fault: PointerError.TableFault)] = [
    (Array(tableBytes([(0, [(1, 2)])]).dropLast()), 20, .truncated), (tableBytes(signature: "BAD!", [(0, [(1, 2)])]), 4, .signature), (tableBytes([]), 8, .empty), (tableBytes([(0, [])]), 14, .empty),
    (tableBytes([(0, [(1, 2)]), (0, [(1, 2)])]), 24, .order), (tableBytes([(0, [(1, 2), (1, 4)])]), 24, .order), (tableBytes([(0, [(1, 2)])]) + [0], 24, .trailing)
]

func accelerationTable(_ rows: [(selector: Double, points: [(Double, Double)])]) throws -> AccelerationTable { try AccelerationTable(parsing: tableBytes(rows).span.bytes) }

private func bytes(_ word: some FixedWidthInteger) -> [UInt8] { withUnsafeBytes(of: word.bigEndian) { bytes in unsafe Array(bytes) } }
private func fixed(_ value: Double) -> [UInt8] { bytes(Int32(value * 65_536)) }

private func tableBytes(signature: String = "@200", _ rows: [(selector: Double, points: [(Double, Double)])]) -> [UInt8] {
    let body = rows.map { selector, points in fixed(selector) + bytes(UInt16(points.count)) + points.flatMap { x, y in fixed(x) + fixed(y) } }
    return fixed(1) + Array(signature.utf8) + bytes(UInt16(rows.count)) + body.joined()
}

// --- [TESTS] ---------------------------------------------------------------------------

struct TransferTests {

    // --- [TABLES]

    @Test(arguments: malformedTables) func aMalformedTableNamesItsFirstWrongWord(bytes: [UInt8], offset: Int, fault: PointerError.TableFault) {
        #expect(throws: PointerError.malformedTable(offset: offset, fault)) { try AccelerationTable(parsing: bytes.span.bytes) }
    }

    @Test func customTablesEncodeInDriverOrderAndRejectCollidingKnots() throws {
        let table = try AccelerationTable(scale: 1, rows: [(0, [SIMD2(1, 2), SIMD2(3, 5)])])
        expectNoDifference(Array(table.data), tableBytes([(0, [(1, 2), (3, 5)])]))
        #expect(throws: PointerError.malformedTable(offset: 24, .order)) { try AccelerationTable(scale: 1, rows: [(0, [SIMD2(1, 2), SIMD2(1 + 1e-8, 3)])]) }
    }

    @Test func crossingRowsInterpolateAtEveryKnotOfBoth() throws {
        let table = try accelerationTable([(0, [(1, 8), (2, 10)]), (1, [(1, 4), (3, 12)])])
        expectNoDifference(try table.points(at: 0), [SIMD2(1, 8), SIMD2(2, 10)])
        expectNoDifference(try table.points(at: 0.25), [SIMD2(1, 5), SIMD2(2, 8.5), SIMD2(3, 12)])
    }

    @Test func aTableIsStoredAsTheBytesItWasReadFrom() throws {
        let rows: [(selector: Double, points: [(Double, Double)])] = [(0, [(1, 8), (2, 10)]), (1, [(1, 4), (3, 12)])]
        let stored = try JSONEncoder().encode(accelerationTable(rows))
        expectNoDifference(Array(try JSONDecoder().decode(Data.self, from: stored)), tableBytes(rows))
        expectNoDifference(try JSONDecoder().decode(AccelerationTable.self, from: stored), try accelerationTable(rows))
    }

    // --- [POINTER]

    @Test func aSingleKnotScalesPastItsSelectorAlongBothAxes() throws {
        let transfer = try PointerTransfer(.table(accelerationTable([(0, [(1, 2)])]), index: 0.5), resolution: 400)
        let moved = try transfer.displacement(for: SIMD2(3, -4), elapsed: nil)
        #expect(abs(moved.x - 2.16) < 1e-12)
        #expect(abs(moved.y + 2.88) < 1e-12)
    }

    @Test(arguments: intervals) func anIntervalCorrectsTheRateOrAFixedMultiplierReplacesIt(elapsed: Duration?, rate: Double?, multiplier: Double, points: Double) throws {
        let transfer = try PointerTransfer(.parametric(ParametricCurve(parabolic: 1)), resolution: 67, reportRate: rate, fixedMultiplier: multiplier)
        let moved = try transfer.displacement(for: SIMD2(4, 0), elapsed: elapsed)
        #expect(abs(moved.x - points) < 1e-12)
    }

    @Test func eachReportAnswersForItsOwnSignedCount() throws {
        let transfer = try PointerTransfer(.parametric(ParametricCurve(parabolic: 1)), resolution: 96)
        let moved = try [3.0, -2, 1].map { count in try transfer.displacement(for: SIMD2(count, 0), elapsed: nil).x * 96 / 67 }
        expectNoDifference(moved.map { points in points.rounded() }, [9, -4, 1])
    }

    @Test func aRatedTransferNeedsItsInterval() throws {
        let transfer = try PointerTransfer(.parametric(ParametricCurve(parabolic: 1)), resolution: 67, reportRate: 100)
        #expect(throws: PointerError.missingInterval) { try transfer.displacement(for: SIMD2(4, 0), elapsed: nil) }
        #expect(throws: PointerError.reversedInterval(.milliseconds(-1))) { try transfer.displacement(for: SIMD2(4, 0), elapsed: .milliseconds(-1)) }
    }

    // --- [WHEEL]

    @Test(arguments: [1.0, -1.0]) func oneWheelCountKeepsItsSignAndUnroundedLines(count: Double) throws {
        let transfer = try WheelTransfer(.parametric(ParametricCurve(linear: 1)), resolution: 9, reportRate: 67)
        let lines = try WheelHistory().receiving(count, elapsed: nil, curve: transfer).output.lines
        #expect(abs(lines - count * (96.0 / 9) * (6_554.0 / 65_536)) < 1e-12)
    }

    // --- [CURVES]

    @Test func interpolationPrecedesRoundingToFixedPoint() throws {
        let (lower, upper) = (try ParametricCurve(linear: 1, quartic: 2 / 65_536), try ParametricCurve(linear: 1, quartic: 3 / 65_536))
        let middle = try ParametricCurve(interpolating: [(0, lower), (1, upper)], at: 0.5)
        expectNoDifference(middle[.quartic], 2.5 / 65_536)
        expectNoDifference(try middle.encoded()[.quartic], 3 / 65_536)
    }

    @Test func higherOrderTangentsSurviveInterpolationAndEncoding() throws {
        let first = try ParametricCurve(linear: 1, cubicRoot: 2, quarticRoot: 5)
        let second = try ParametricCurve(linear: 1, cubicRoot: 4, quarticRoot: 7)
        let middle = try ParametricCurve(interpolating: [(0, first), (1, second)], at: 0.5).encoded()
        let response = AccelerationCurve.parametric(first)
        #expect(abs(response(3) - cbrt(20.0)) < 1e-12)
        #expect(abs(response(5) - cbrt(44.0)) < 1e-12)
        let boundary = cbrt(44.0)
        let beyond = (44 * boundary + 16 * boundary).squareRoot().squareRoot()
        #expect(abs(response(6) - beyond) < 1e-12)
        expectNoDifference([middle[.cubicRoot], middle[.quarticRoot]], [3, 6])
        #expect(throws: PointerError.malformedCurve(row: nil, .quarticRoot)) { try first.replacing(.quarticRoot, with: 1) }
    }

    @Test func aRootSegmentContinuesFromItsOwnTransition() throws {
        let curve = try AccelerationCurve.parametric(ParametricCurve(linear: 2, rollOff: 2))
        expectNoDifference(curve(2), 4)
        #expect(abs(curve(3) - 18.0.squareRoot()) < 1e-12)
    }

    @Test func aCurveRunsThroughItsGainsItsTangentAndItsRoot() throws {
        let gains = try AccelerationCurve.parametric(ParametricCurve(linear: 1, cubic: 0.5, quartic: 0.25))
        expectNoDifference([gains.gain(at: 2, scale: 1), gains(2)], [1.53125, 3.0625])
        let segments = try AccelerationCurve.parametric(ParametricCurve(linear: 1, parabolic: 1, knee: 2, rollOff: 4))
        expectNoDifference([1, 2, 3, 4, 6].map { speed in segments(speed) }, [2, 6, 11, 16, 24])
    }

    @Test(arguments: [(2.5, 3.0), (2, 1)]) func equallyNearReadingsKeepTheIndexNearestTheCurrentOne(current: Double, index: Double) throws {
        expectNoDifference(try AccelerationCurve.selection(among: [1, 3], nearest: 3, current: current, by: .difference) { index in index + 1 }.index, index)
    }

    @Test func aRatioWeighsAReadingByTheSmallerOfThePair() throws {
        expectNoDifference(try AccelerationCurve.selection(among: [1, 2], nearest: 2, current: 1.5) { index in index * index }.index, 1)
        expectNoDifference(try AccelerationCurve.selection(among: [1, 2], nearest: 2.1, current: 1.5) { index in index * index }.index, 2)
    }

    @Test func aSeriesOutOfOrderAndAGainBeyondFixedPointAreRefused() throws {
        let curve = try ParametricCurve(linear: 1)
        #expect(throws: PointerError.malformedCurve(row: 1, nil)) { try ParametricCurve(interpolating: [(1, curve), (1, curve)], at: 1) }
        #expect(throws: PointerError.malformedCurve(row: nil, nil)) { try ParametricCurve(interpolating: [], at: 1) }
        #expect(throws: PointerError.unrepresentable(40_000)) { try ParametricCurve(linear: 40_000).encoded() }
    }

    @Test func transitionsThatRoundTogetherCannotBeEncoded() throws {
        let curve = try ParametricCurve(linear: 1, knee: 1, rollOff: 1 + 1e-7)
        #expect(throws: PointerError.unrepresentable(1 + 1e-7)) { try curve.encoded() }
    }
}
