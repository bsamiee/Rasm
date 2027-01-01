internal import Concurrency
private import Encoding
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct QueueClock: Sendable {
    struct Turn: Sendable {
        fileprivate let clock: QueueClock
        fileprivate let pace: scheduling_pace
        fileprivate var claim: Int64
        fileprivate var committed: Int64 = 0

        mutating func commit() throws(RenderingError) {
            let instant = clock.now
            let accepted = unsafe scheduling_clock_commit(scheduling_clock_of(clock.queue), pace, instant, &claim)
            try RenderingError.require(accepted != 0, .renderTimedOut(.seconds(Double(pace.timeout))))
            committed = instant
        }

        func land(from start: TimeInterval, to end: TimeInterval, error: NSError?) -> FrameSchedule.Feedback {
            let instant = clock.now
            var measured = start > 0 ? end - start : 0
            let shared = unsafe scheduling_clock_of(clock.queue)
            let occupied = unsafe scheduling_clock_occupied(shared, committed, instant, &measured)
            unsafe scheduling_clock_land(shared, pace, instant, claim, occupied)
            extendLifetime(clock.queue)
            return .init(start: measured > 0 ? start : 0, end: measured > 0 ? end : 0, error: error, occupied: occupied)
        }

        func leave() { unsafe scheduling_clock_land(scheduling_clock_of(clock.queue), pace, committed, claim, 0) }
    }

    private let queue: any MTL4CommandQueue

    init(queue: any MTL4CommandQueue) { self.queue = queue }

    private var now: Int64 { Int64(clamping: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }

    func claim(_ stated: scheduling_pace) -> Turn? { claim(scheduling_pace_resolve(stated), at: now, within: .infinity).turn }

    private func claim(_ pace: scheduling_pace, at instant: Int64, within remaining: TimeInterval) -> (turn: Turn?, delay: Duration) {
        var claim: Int64 = 0
        let wait = unsafe scheduling_clock_enter(scheduling_clock_of(queue), pace, instant, &claim)
        let longest = Double(max(pace.command, scheduling_pace.shared.command))
        return (wait == 0 ? Turn(clock: self, pace: pace, claim: claim) : nil, .seconds(min(wait, longest, remaining)))
    }

    func enter(_ stated: scheduling_pace) async throws(RenderingError) -> Turn {
        let pace = scheduling_pace_resolve(stated)
        let timeout = Duration.seconds(Double(pace.timeout))
        let entered = now
        func attempt() throws(RenderingError) -> (turn: Turn?, delay: Duration)? {
            try RenderingError.checkCancellation()
            let instant = now
            let left = unsafe scheduling_clock_remaining(scheduling_clock_of(queue), pace, entered, instant)
            return left > 0 ? claim(pace, at: instant, within: left) : nil
        }
        while let next = try attempt() {
            switch next.turn {
            case let turn?: return turn
            case nil: do { try await Task.sleep(for: next.delay, clock: .suspending) } catch { throw .cancelled }
            }
        }
        throw .renderTimedOut(timeout)
    }
}
