internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import CustomDump
internal import Desktop
internal import Foundation
internal import Pointer
internal import Tagged
internal import TestSupport
internal import Testing
internal import Trackpad
internal import WindowServer

@testable internal import WindowControl

// --- [FIXTURES] ------------------------------------------------------------------------

extension [DesktopEvent] {
    fileprivate func deliveredToBusyReader(limit: Int) async -> Self {
        let queued = Deferred<Void, Never>()
        let coalesced = self.async.coalesced(
            by: { [last] event in
                (event == last ? queued : nil)?.resolve()
                return event.coalescingKey
            }, limit: limit)
        return await Self(
            coalesced.map { event in
                _ = await queued.outcome()
                return event
            })
    }
}

// --- [TESTS] ---------------------------------------------------------------------------

@Suite(.timeLimit(.minutes(1))) struct DesktopEventTests {
    private static let drags = [Duration.zero, .seconds(1)].flatMap { start in
        let grip = DragGrip(window: DesktopFixtures.makeWindow(id: 1).record(), origin: CGPoint(x: 960, y: 560), beganAt: start)
        return [GesturePhase.began, .changed, .changed, .ended].enumerated().map { step, phase in
            DesktopEvent.input(.dragHover(DragHoverEvent(grip: grip, cursor: CGPoint(x: 200 + step, y: 200), phase: phase)))
        }
    }

    // --- [BACKLOG]

    @Test func aBusyReaderStillGetsTheEndOfEachDrag() async {
        let received = await Self.drags.deliveredToBusyReader(limit: 3)
        expectNoDifference(received, [0, 2, 3, 4, 6, 7].map { index in Self.drags[index] })
    }

    @Test func aReaderThatLostEventsIsToldBeforeTheNextOne() async {
        let (events, lost) = (Broadcast<DesktopEvent>(), Recorded<Int>())
        let surviving = events.stream(bufferingNewest: 2).desktopEvents(onDrop: lost.append, mapping: \.self)
        Self.drags.forEach(events.yield)
        events.finish()
        let received = await Array(surviving)
        expectNoDifference(received, [.interactionCancelled] + Self.drags.suffix(2))
        expectNoDifference(lost.elements, [6])
    }

    @Test func aBusyReaderKeepsTheReversalBeforeLift() async throws {
        let path: [(TouchRecognizer.Transition, CGFloat, Int)] = [(.began, 0.75, 0), (.changed, 0.55, 50), (.changed, 0.65, 100), (.ended(.lifted), 0.65, 110)]
        let events = path.map { transition, x, time in DesktopFixtures.swipe(transition, at: x, time: .milliseconds(time)) }
        let received = await events.deliveredToBusyReader(limit: events.count)
        expectNoDifference(received, events)
        let gestures = received.compactMap { event in event[case: \.input]?[case: \.trackpadGesture] }
        let origin = try #require(gestures.first).centroid.x
        let lifted = try #require(gestures.last)
        func position(_ gesture: TrackpadGestureEvent) -> CGPoint { CGPoint(x: (origin - gesture.centroid.x) * 1_000, y: 0) }
        let tracker = gestures.dropLast().reduce(VelocityEstimator(.smoothed(weight: 1))) { tracker, gesture in tracker.recording(position(gesture), at: gesture.timestamp) }
        let release = try #require(tracker.velocity(releasedAt: position(lifted), time: lifted.timestamp))
        #expect(abs(release.dx + 2_000) < 1e-9)
        #expect(release.dy == 0)
    }

    // --- [PUBLICATION]

    @Test func aReaderWhoReturnsIsToldOfTheStateItMissed() async {
        var publication = DesktopPublication()
        let states = [1, 2].map { id in DesktopFixtures.makeState(windows: [DesktopFixtures.makeWindow(id: id)]) }
        var first: AsyncStream<DesktopSnapshot>? = publication.stream(of: states[0])
        let opening = await first?.first { _ in true }
        first = nil
        [states[1], states[0], states[1]].forEach { state in publication.publish(state) }
        var second = publication.stream(of: states[1]).makeAsyncIterator()
        let resumed = await second.next()
        publication.publish(states[0])
        publication.changes.finish()
        let changed = await second.next()
        let end = await second.next()
        expectNoDifference([opening, resumed, changed, end].map { $0?.focusedWindowID }, [1, 2, 1, nil])
        expectNoDifference([opening, resumed, changed].map { $0?.windows.map(\.id) }, [[1], [2], [1]])
    }

    // --- [NAVIGATION]

    @Test(
        arguments: [
            (.next, 4, 5, 3, 0), (.previous, 0, 5, 3, 4), (.down, 1, 5, 3, 4), (.down, 3, 5, 3, 4), (.up, 1, 5, 3, 0), (.last, 0, 5, 3, 4), (.next, .max - 1, .max, .max, 0),
            (.previous, 0, .max, .max, .max - 1), (.down, .max - 1, .max, .max, .max - 1), (.up, .max - 1, .max, .max, 0)
        ] as [(SwitcherNavigation, Int, Int, Int, Int)]) func aStepWrapsAlongARowAndStopsAtAColumnsEnd(step: SwitcherNavigation, index: Int, count: Int, columns: Int, expected: Int)
    { expectNoDifference(step.destination(from: index, count: count, columns: columns), expected) }

    // --- [MESSAGES]

    @Test(arguments: [("Saved", 1, 1), ("Nothing to undo here", 1, 2), ("Nothing to undo here", 0, 0)]) func aMessageStaysAsLongAsItTakesToReadUnlessMessagesAreOff(
        message: String, shortest: Int, expected: Int
    ) {
        var policy = DesktopPolicy.standard
        (policy.flashDuration, policy.flashDurationPerWord) = (.seconds(shortest), .milliseconds(500))
        expectNoDifference(policy.flashDuration(reading: message), .seconds(expected))
    }
}
