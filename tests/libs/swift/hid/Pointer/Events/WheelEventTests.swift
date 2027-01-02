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

    @Test func oneFixedPointUnitIsTheQuartzResolution() throws {
        let event = try scroll([.scrollWheelEventFixedPtDeltaAxis1: 1])
        expectNoDifference(WheelEvent.Quartz.resolution, event.getDoubleValueField(.scrollWheelEventFixedPtDeltaAxis1))
    }

    @Test func aDepthOnlyLineEventUsesItsOwnScale() {
        let sample = WheelEvent(delta: .zero, depth: -2, unit: .lines, timing: .init(direct: [], timestamp: now))
        #expect(sample.hasMotion)
        expectNoDifference(sample.points(perLine: SIMD3(4, 5, 6)), SIMD3(0, 0, -12))
    }

    @Test func aWheelPermutationPreservesTheUnselectedAxisAndAllThreeUnits() throws {
        let source = try CGEventSource.synthetic(pointsPerLine: 10)
        let event = try source.scrollWheel(SIMD2(20, -10), depth: 30)
        event.rewriteScroll(transform: .init(permutation: .yxz, scale: SIMD3(-2, 1, 1)), suppressing: .horizontal)
        let record = try #require(WheelEvent.Quartz(event))
        expectNoDifference(record.lineDelta, SIMD3(0, 2, 3))
        expectNoDifference(record.fractionalDelta, SIMD3(0, 2, 3))
        expectNoDifference(record.displacement(pointsPerLine: 10), SIMD3(0, 20, 30))
    }

    @Test func aDivertedWheelAndAConsumedImpulseLeaveTheThirdAxisIndependent() throws {
        let transform = WheelEvent.Transform(permutation: .zxy, scale: SIMD3(-2, 1, 4))
        let source = try CGEventSource.synthetic(pointsPerLine: 10)
        let event = try source.scrollWheel(SIMD2(20, -10), depth: 30)
        let diverted = transform.output(for: WheelEvent.Axes.vertical)
        expectNoDifference(diverted, .depth)
        event.rewriteScroll(transform: transform, suppressing: diverted)
        let record = try #require(WheelEvent.Quartz(event))
        let consumed = record.consumeImpulses(pointsPerLine: 10) { (axis: WheelEvent.Axis, amount: Double) in axis == .horizontal && amount == -60 }
        event.rewriteScroll(suppressing: consumed)
        expectNoDifference(try #require(WheelEvent.Quartz(event)).pointDelta, SIMD3(0, 20, 0))
    }

    @Test func pointerMovementPreservesSignedDeltasBeyondTheWheelWord() throws {
        let event = try #require(CGEvent(mouseEventSource: nil, mouseType: .mouseMoved, mouseCursorPosition: .zero, mouseButton: .left))
        let delta = SIMD2<Double>(40_000, -60_000)
        expectNoDifference(event.rewritePointer(from: .zero, by: delta), CGPoint(x: 40_000, y: -60_000))
        expectNoDifference(event.pointerDelta, delta)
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
