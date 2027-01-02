internal import CustomDump
internal import HIDDevices
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let boot = SuspendingClock().systemEpoch
private let timebase = HIDConnection.Event.Timestamp.Timebase(numerator: 125, denominator: 3)

private let intervals: [(start: HIDConnection.Event.Timestamp, end: HIDConnection.Event.Timestamp, speed: Double?)] = [
    (.ioKit(1_000_000, timebase), .ioKit(1_240_000, timebase), 3.5921), (.coreHID(boot), .coreHID(boot + .milliseconds(10)), 3.5921), (.ioKit(0, timebase), .ioKit(1_240_000, timebase), nil),
    (.coreHID(boot), .ioKit(1_240_000, timebase), nil), (.ioKit(1_000_000, timebase), .ioKit(1_000_000, timebase), nil)
]

private let parabola = CurveCalibration.Request(low: 2, ratio: 5 / 4, knee: 1.5, rise: .parabolic, rollOff: nil)

// --- [TESTS] ---------------------------------------------------------------------------

struct CalibrationTests {

    // --- [MEASUREMENT]

    @Test(arguments: intervals) func aReportTakesItsSpeedFromTheSourceClockAndItsTravelFromEachAxis(start: HIDConnection.Event.Timestamp, end: HIDConnection.Event.Timestamp, speed: Double?) throws {
        let (horizontal, vertical) = (try PointerCalibration(dpi: 800, reportRate: 100), try PointerCalibration(dpi: 1_200, reportRate: 100))
        let elapsed = start.duration(to: end)
        let measured = try PointerCalibration.measure(SIMD2(8, -12), horizontal: horizontal, vertical: vertical, elapsed: elapsed)
        #expect(abs(measured.millimeters.x - 0.254) < 1e-12)
        #expect(abs(measured.millimeters.y + 0.254) < 1e-12)
        expectNoDifference(measured.centimetersPerSecond.map { speed in (speed * 10_000).rounded() / 10_000 }, speed)
    }

    // --- [RESOLUTIONS]

    @Test(arguments: [(1_000, 0.6875, 1_400), (1_200, 0.625, 1_500)]) func aMatchedResolutionPutsOneCountOnOnePixel(dpi: Int, pointsPerCount: Double, matched: Int) throws {
        let sensor = try PointerCalibration(dpi: Double(dpi), backingScale: 2)
        let match = try #require(try sensor.matching(pointsPerCount: pointsPerCount, pixelsPerCount: 1, in: .init(200...2_000, step: 50)))
        expectNoDifference(match.dpi, matched)
        expectNoDifference(match.pointsPerCount, 0.5)
    }

    @Test func restrictedStopsKeepTheirOwnGrid() throws {
        let stops = try PointerCalibration.Resolutions(225...500, step: 50)
        let narrowed = try #require(stops.restricted(to: 260...370))
        expectNoDifference([try narrowed.nearest(to: 200), try narrowed.nearest(to: 400)], [275, 325])
        let sensor = try PointerCalibration(dpi: 500, backingScale: 1)
        expectNoDifference(try sensor.matching(pointsPerCount: 0.75, pixelsPerCount: 1, in: stops)?.dpi, 375)
        expectNoDifference(try sensor.matching(pointsPerCount: 0.75, pixelsPerCount: 1, in: narrowed)?.dpi, nil)
        expectNoDifference(try sensor.matching(pointsPerCount: 0.65, pixelsPerCount: 1, in: narrowed)?.dpi, 325)
        expectNoDifference(stops.restricted(to: 280...320), nil)
        expectNoDifference(try PointerCalibration.Resolutions([350, 450, 800, 1_000]).nearest(to: 625), 800)
    }

    @Test func anIndexReachesItsTargetBetweenRowsAndOnTheEncodedGrid() throws {
        let sensor = try PointerCalibration(dpi: 1_000, reportRate: 1_000, backingScale: 2)
        let table = try accelerationTable([(0, [(1, 2)])])
        let transfer = try PointerTransfer(.table(table, index: 0), resolution: 400)
        let selection = try sensor.index(in: table, matchingPointsPerCount: 0.72, at: 10, through: transfer, allowed: 0...1, current: 0)
        #expect(abs(selection.accepted.index - 0.5) < 1e-9)
        #expect(abs(selection.encoded.index - 0.5) <= 1 / 65_536)
        expectNoDifference((selection.encoded.index * 65_536).rounded(), selection.encoded.index * 65_536)
    }

    // --- [CURVES]

    @Test func anUnreachableRatioStopsAtZeroLinearGain() throws {
        let curve = try CurveCalibration(thumbReference: 1)
        let projected = try curve.projecting(.ratio(3), from: .init(low: 1, ratio: 1.5, knee: 2, rise: .parabolic, rollOff: nil))
        expectNoDifference([projected.requested.ratio, projected.accepted.ratio, projected.accepted.low], [3, 2, 1])
        #expect(abs(projected.parameters[.linear]) < 1e-12)
        #expect(throws: PointerError.singular) { try curve.projecting(.ratio(1.5), from: projected.parameters, reference: 1) }
    }

    @Test(arguments: [(nil, 5 / 4), (31 / 12, 31 / 24)] as [(Double?, Double)]) func aMovedKneeKeepsItsRatioOrTakesItsOwnValue(value: Double?, ratio: Double) throws {
        let projected = try CurveCalibration(thumbReference: 1).projecting(.knee(at: 2, value: value), from: parabola)
        #expect(abs(projected.accepted.ratio - ratio) < 1e-12)
        expectNoDifference([projected.accepted.knee, projected.accepted.low], [2, 2])
    }

    @Test func readingsOfOneCurveFitItExactly() throws {
        let readings = [1, 1.5, 2].map { speed in (speed: speed, value: 1 + speed, weight: 1.0) }
        let fit = try CurveCalibration(thumbReference: 1).fitting(low: 2, samples: readings, knees: [1.5, 2])
        #expect(abs(fit.projection.accepted.ratio - 1.5) < 1e-9)
        #expect(fit.maximumError < 1e-9)
        expectNoDifference(fit.projection.accepted.knee, 2)
        expectNoDifference(fit.projection.accepted.rise, .parabolic)
    }

    @Test func aRollOffStaysAtItsTransitionWhileGainStillRises() throws {
        let (calibration, curve) = (try CurveCalibration(thumbReference: 0.5), try ParametricCurve(parabolic: 1, knee: 1, rollOff: 2))
        let reading = try calibration.reading(of: curve)
        expectNoDifference([reading.knee, reading.rollOff, reading.limitingGain], [1, 2, 2])
        let gains = try [2, 2.5, 3].map { (speed: Double) throws(PointerError) in try calibration.value(at: speed, using: curve) }
        let expected: [Double] = [1.5, 15.0.squareRoot() / 2.5, 21.0.squareRoot() / 3]
        #expect(gains.elementsEqual(expected) { gain, target in abs(gain - target) < 1e-12 })
    }

    @Test func aScrollKneeReadsBackThroughItsIntervalWeight() throws {
        let sensor = try PointerCalibration(dpi: 400, reportRate: 120, pointsPerMillimeter: 4)
        let curve = try ParametricCurve(linear: 1, knee: 6.200_794_46)
        let transfer = try WheelTransfer(.parametric(curve), resolution: 400, reportRate: 67)
        let calibration = try CurveCalibration(scroll: sensor, through: transfer, pointsPerLine: 10)
        let knee = try #require(try calibration.reading(of: curve).knee)
        #expect(abs(knee - 20.42) < 0.005)
    }

    // --- [SPEEDS]

    @Test func anEditChangesOnlyTheTermItNames() throws {
        let request = CurveCalibration.Request(low: 10, ratio: 1.5, knee: 20, rise: .cubic, rollOff: nil)
        let edited = try CurveCalibration(thumbReference: 1).applying(.ratio(2), to: request)
        expectNoDifference([edited.low, edited.knee, edited.rollOff], [10, 20, nil])
        #expect(abs(edited.ratio - 2) < 1e-9)
    }

    @Test func speedsKeepEveryNonnegativeReading() throws {
        let distribution = SpeedDistribution([-1, 2, 4, 8, 16])
        expectNoDifference([distribution.maximum, distribution.quantile(0), distribution.quantile(0.5), distribution.quantile(1)], [16, 2, 8, 16])
        let bins = try distribution.bins(countSpeed: 2, wholeCounts: 4, perDoubling: 2)
        expectNoDifference(bins.map(\.count), [1, 1, 1, 1])
        expectNoDifference(SpeedDistribution([]).quantile(0.5), nil)
    }

    @Test func aSummaryRetainsRankOrderAndCountsOnlyUsableSpeeds() throws {
        let distribution = SpeedDistribution([3, 1, -1, 2, 1, .infinity])
        let summary = try distribution.summary(countSpeed: 1, quantiles: [1, 0, 0.5, 0])
        expectNoDifference(summary.samples, 4)
        expectNoDifference(summary.quantiles.map(\.rank), [1, 0, 0.5, 0])
        expectNoDifference(summary.quantiles.map(\.value), [3, 1, 2, 1])
        expectNoDifference(summary.bins.map(\.count), [2, 1, 1])
        #expect(throws: PointerError.invalidQuantity(2)) { try distribution.summary(countSpeed: 1, quantiles: [2]) }
    }

    @Test func fittingWeightsTheObservedMedianOfEachBinByItsPopulation() throws {
        let distribution = SpeedDistribution([1, 1.5, 1.5, 2])
        let calibration = try CurveCalibration(thumbReference: 1, limits: .init(ratio: 1...1))
        let fit = try distribution.fit(calibration, rises: [.parabolic]) { $0 + 1 }
        expectNoDifference(fit.samples, 4)
        expectNoDifference(fit.bins, 2)
        expectNoDifference(fit.parameters[.linear], 2)
        expectNoDifference(fit.maximumError, 1)
        expectNoDifference(fit.squaredError, 1.75)
    }

    @Test func stepRatesMergeOneNotchAndNeverSpanAReversal() {
        let rates = SpeedDistribution.stepRates(of: [(1, .zero), (1, .milliseconds(1)), (2, .milliseconds(100)), (-1, .milliseconds(150))])
        expectNoDifference(rates.map { rate in rate.rounded() }, [20, 20])
    }
}
