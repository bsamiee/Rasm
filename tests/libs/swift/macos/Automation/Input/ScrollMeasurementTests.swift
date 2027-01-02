internal import CoreGraphics
internal import Pointer
internal import Testing

@testable internal import Automation

// --- [TESTS] ---------------------------------------------------------------------------

struct ScrollMeasurementTests {
    @Test func replayDeliversOpposingVerticalEventsToTheSameView() async throws {
        let source = try CGEventSource.synthetic(pointsPerLine: 10)
        let event = try source.scrollWheel(SIMD2(0, -20), at: .zero, flags: [])
        let sample = try #require(WheelEvent.Quartz(event))
        let recording = try InputRecording([sample], time: { _ in .zero })
        let result = try await ScrollMeasurement.measure(
            recording, mirroring: [[], .vertical], tag: source.userData, pointsPerLine: source.pixelsPerLine, viewport: CGSize(width: 320, height: 240), within: .seconds(5), clock: SuspendingClock())
        #expect(result.travel.map(\.events) == [1, 1])
        #expect(result.travel.map(\.net.x) == [0, 0])
        let outward = try #require(result.travel.first)
        let mirror = try #require(result.travel.last)
        #expect(outward.net.y > 0)
        #expect(mirror.net.y < 0)
        #expect(result.isComplete)
    }

    @Test func mirrorContinuesFromTheTurnAndRetainsAnIntermediateEdge() {
        let document = CGRect(x: 0, y: 0, width: 120, height: 100)
        let start = CGRect(x: 50, y: 40, width: 20, height: 20)
        let edge = start.offsetBy(dx: 50, dy: -12.5)
        let turn = start.offsetBy(dx: 20, dy: -8)
        let end = start.offsetBy(dx: 0.5, dy: 1)
        let outward = [edge, edge, turn].reduce(ScrollMeasurement.Travel(mirroring: [], events: 3)) { travel, bounds in travel.observing(bounds, from: start, in: document) }
        let mirror = ScrollMeasurement.Travel(mirroring: [.horizontal, .vertical], events: 3).observing(end, from: turn, in: document)
        let measurement = ScrollMeasurement(travel: [outward, mirror])
        #expect(outward.changes == 2)
        #expect(outward.positive == SIMD2(50, 12.5))
        #expect(outward.negative == SIMD2(30, 4.5))
        #expect(outward.reachedEdge)
        #expect(!outward.isClipped)
        #expect(!mirror.reachedEdge)
        #expect(mirror.net == SIMD2(-19.5, -9))
        #expect(measurement.returnError == SIMD2(0.5, -1))
        #expect(measurement.sent == 6)
        #expect(measurement.isComplete)
    }

    @Test func blockedInputIsCountedEvenWhenTheViewportCannotMove() {
        let frame = CGRect(x: 0, y: 0, width: 240, height: 160)
        let pass = ScrollMeasurement.Travel(mirroring: [], events: 1).observing(frame, from: frame, in: frame, constrained: true)
        let measurement = ScrollMeasurement(travel: [pass])
        #expect(pass.isClipped)
        #expect(pass.changes == 0)
        #expect(measurement.sent == 1)
        #expect(!measurement.isComplete)
    }
}
