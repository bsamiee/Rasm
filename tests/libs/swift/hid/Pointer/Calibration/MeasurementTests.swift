internal import CoreGraphics
internal import CustomDump
internal import Foundation
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let sensor = Result { () throws(PointerError) in try PointerCalibration(dpi: 1_000, reportRate: 100) }

private func wheel(_ phase: CGMomentumScrollPhase = .none, points: Int64 = 0, raw: Double = 0) throws -> WheelEvent.Quartz {
    let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0))
    event.setIntegerValueField(.scrollWheelEventMomentumPhase, value: Int64(phase.rawValue))
    event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: points)
    event.setDoubleValueField(.scrollWheelEventRawDeltaAxis1, value: raw)
    return try #require(WheelEvent.Quartz(event))
}

// --- [TESTS] ---------------------------------------------------------------------------

struct MeasurementTests {
    @Test func reportsGiveTheirSpeedAndTheirRate() throws {
        var measurement = try PointerMeasurement(capacity: 8)
        try [0, 10, 20].forEach { milliseconds in try measurement.move(SIMD2(40, 0), at: .milliseconds(milliseconds), sensor: sensor.get()) }
        try measurement.move(.zero, at: .milliseconds(25), sensor: sensor.get())
        let reading = try measurement.reading(at: .seconds(1))
        expectNoDifference(reading.reportRate, 100)
        expectNoDifference(reading.speeds.maximum.map { speed in (speed * 1_000).rounded() / 1_000 }, 10.16)
    }

    @Test func aBoundedBufferKeepsItsLatestUsableValues() {
        var recent = Recent(capacity: 2)
        expectNoDifference([1, 0, 2, Double.infinity, 3].map { value in recent.record(value) }, [true, false, true, false, true])
        expectNoDifference(Array(recent.values), [2, 3])
    }

    @Test func aNotchIsMeasuredOnceItsWindowPasses() throws {
        var measurement = try PointerMeasurement(capacity: 8)
        func turn(_ count: Int64, along axis: WheelEvent.Axis = .vertical, at milliseconds: Int) {
            measurement.receive(.init(axis: axis, count: count, timestamp: .milliseconds(milliseconds), countsPerStep: axis == .vertical ? 15 : nil), steps: 0)
        }
        (0..<7).forEach { index in turn(2, at: 10 * index) }
        turn(1, along: .horizontal, at: 65)
        expectNoDifference(try measurement.reading(at: .milliseconds(100)).subdivision, nil)
        expectNoDifference(try measurement.reading(at: .milliseconds(300)).subdivision?.countsPerTurn, 14)
        turn(2, at: 400)
        expectNoDifference(try measurement.reading(at: .milliseconds(900)).subdivision?.countsPerTurn, 14)
    }

    @Test func aGlideYieldsTheTimeConstantOfItsDecay() throws {
        var measurement = try PointerMeasurement(capacity: 8)
        func receive(_ record: WheelEvent.Quartz, at milliseconds: Int) throws {
            let timing = try #require(record.timing(readAt: .zero))
            let stamped = WheelEvent.Timing(direct: timing.direct, timestamp: .milliseconds(milliseconds), momentum: timing.momentum)
            try measurement.receive(record, at: stamped, pointsPerLine: 10, countingStepsAlong: [.vertical])
        }
        try receive(wheel(.begin), at: 0)
        try [1_000, 500, 250].enumerated().forEach { step, points in try receive(wheel(.continuous, points: Int64(points)), at: 50 * (step + 1)) }
        let constant = try #require(try measurement.reading(at: .seconds(1)).timeConstant)
        let milliseconds = constant / Duration.milliseconds(1)
        #expect(abs(milliseconds - 100 / log(4.0)) < 0.001)
    }

    @Test func onlyAxesTheDeviceLeavesUnreportedAreCountedFromTheEvent() throws {
        var measurement = try PointerMeasurement(capacity: 8)
        let notch = try wheel(raw: 1)
        try [0, 100].forEach { milliseconds in
            try measurement.receive(notch, at: .init(direct: [], timestamp: .milliseconds(milliseconds)), pointsPerLine: 10, countingStepsAlong: [.vertical])
            try measurement.receive(notch, at: .init(direct: [], timestamp: .milliseconds(milliseconds)), pointsPerLine: 10, countingStepsAlong: [])
        }
        expectNoDifference(try measurement.reading(at: .seconds(1)).rates(along: .vertical).median, 10)
    }

    // --- [CLAIMS]

    @Test func aClaimReturnsTheValueFoundBeforeTheFirstWrite() {
        let first = PointerHardware.Claim<Int>.settling(800, requesting: 1_600, prior: nil, observed: 1_600)
        expectNoDifference(first, PointerHardware.Claim(original: 800, installed: 1_600))
        let second = PointerHardware.Claim<Int>.settling(1_600, requesting: 3_200, prior: first, observed: 3_200)
        expectNoDifference(second?.original, 800)
        expectNoDifference(PointerHardware.Claim<Int>.settling(3_200, requesting: 800, prior: second, observed: 800), nil)
        expectNoDifference(PointerHardware.Claim<Int>.settling(3_200, requesting: 400, prior: second, observed: nil), PointerHardware.Claim(original: 800, installed: 3_200, pending: 400))
        expectNoDifference(PointerHardware.Claim<Int>.settling(1_200, prior: second, observed: 1_200), nil)
    }
}
