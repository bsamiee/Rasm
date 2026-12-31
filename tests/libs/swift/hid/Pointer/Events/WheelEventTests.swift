internal import AppKit
internal import CoreGraphics
internal import CustomDump
internal import Testing

@testable internal import Pointer

// --- [FIXTURES] ------------------------------------------------------------------------

private let now = Duration.seconds(1_000)

private let stages: [(direct: NSEvent.Phase, momentum: NSEvent.Phase, stage: WheelEvent.Timing.Stage)] = [
    ([], [], .impulse), (.mayBegin, [], .preview), (.began, [], .gesture(.began)), (.stationary, [], .gesture(.changed)), ([.began, .changed], [], .gesture(.began)),
    ([.changed, .ended], [], .gesture(.ended)), ([.ended, .cancelled], [], .gesture(.cancelled)), (.changed, .began, .momentum(.began)), ([], .ended, .momentum(.ended)), ([], .mayBegin, .ignored)
]

private let motions: [(delta: CGVector, hasMotion: Bool)] = [(CGVector(dx: 0, dy: -1), true), (.zero, false), (CGVector(dx: 1, dy: CGFloat.infinity), false), (CGVector(dx: CGFloat.nan, dy: 1), false)]

private func scroll(_ fields: KeyValuePairs<CGEventField, Int64>) throws -> CGEvent {
    let event = try #require(CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 2, wheel1: 0, wheel2: 0, wheel3: 0))
    fields.forEach { field, value in event.setIntegerValueField(field, value: value) }
    return event
}

private func wheel(_ delta: CGVector, _ unit: WheelEvent.Unit = .lines) -> WheelEvent { WheelEvent(delta: delta, unit: unit, timing: .init(direct: [], timestamp: now)) }

// --- [TESTS] ---------------------------------------------------------------------------

struct WheelEventTests {
    @Test(arguments: stages) func momentumOutranksTheDirectPhase(direct: NSEvent.Phase, momentum: NSEvent.Phase, stage: WheelEvent.Timing.Stage) {
        expectNoDifference(WheelEvent.Timing(direct: direct, timestamp: now, momentum: momentum).stage, stage)
    }

    @Test func anEventAndItsRecordAgreeOnMotionAndTiming() throws {
        let event = try scroll([.scrollWheelEventScrollPhase: 2, .scrollWheelEventMomentumPhase: 3, .scrollWheelEventFixedPtDeltaAxis1: -32_768])
        let record = try #require(WheelEvent.Quartz(event))
        expectNoDifference(record.fractionalDelta, SIMD3(0, -0.5, 0))
        let timing = try #require(WheelEvent.Timing(scrollEvent: event, readAt: now))
        expectNoDifference(record.timing(readAt: now), timing)
        expectNoDifference(timing.direct, .changed)
        expectNoDifference(timing.stage, .momentum(.ended))
    }

    @Test func aMomentumOptionOnlyProvidesTimingWithAPhase() throws {
        expectNoDifference(WheelEvent.Timing(SIMD3(0, 0, 1), at: now), nil)
        let event = try scroll([.scrollWheelEventMomentumOptionPhase: 1])
        let record = try #require(WheelEvent.Quartz(event))
        expectNoDifference(record.phaseWords, SIMD3(0, 1, 1))
        expectNoDifference(record.timing(readAt: now)?.stage, .momentum(.began))
        expectNoDifference(WheelEvent.Timing(scrollEvent: event, readAt: now), record.timing(readAt: now))
        expectNoDifference(try WheelEvent.Timing(scrollEvent: scroll([:]), readAt: now)?.stage, .impulse)
    }

    @Test func linesTakeTheSizeOfTheirOwnAxis() {
        let (delta, size) = (CGVector(dx: 2, dy: -3), CGSize(width: 10, height: 20))
        expectNoDifference(wheel(delta).points(lineSize: size), CGVector(dx: 20, dy: -60))
        expectNoDifference(wheel(delta, .points).points(lineSize: size), delta)
    }

    @Test(arguments: motions) func motionNeedsAFiniteNonzeroDelta(delta: CGVector, hasMotion: Bool) { #expect(wheel(delta).hasMotion == hasMotion) }

    @Test func onlyAnActiveGesturePhaseConverts() throws {
        let phases = [CGGesturePhase.began, .changed, .ended, .cancelled, CGGesturePhase.none, .mayBegin, try #require(CGGesturePhase(rawValue: 99))]
        expectNoDifference(phases.map { phase in GesturePhase(gesture: phase) }, [.began, .changed, .ended, .cancelled, nil, nil, nil])
    }
}
