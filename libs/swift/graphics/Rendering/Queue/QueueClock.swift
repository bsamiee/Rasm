internal import Concurrency
internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct QueueClock: Sendable {
    struct Turn: Sendable {
        fileprivate let pace: scheduling_pace
        fileprivate let claim: Int64
        fileprivate let committed: Int64
    }

    private let queue: any MTL4CommandQueue

    init(queue: any MTL4CommandQueue) { self.queue = queue }

    private var now: Int64 { Int64(clamping: clock_gettime_nsec_np(CLOCK_UPTIME_RAW)) }

    func claim(_ pace: scheduling_pace, within remaining: TimeInterval = .infinity) -> (turn: Turn?, delay: Duration) {
        var claim: Int64 = 0
        let instant = now
        let wait = unsafe scheduling_clock_enter(scheduling_clock_of(queue), pace, instant, &claim)
        let longest = Double(max(pace.command, scheduling_pace.shared.command))
        return (wait == 0 ? Turn(pace: pace, claim: claim, committed: 0) : nil, .seconds(min(wait, longest, remaining)))
    }

    func enter(_ stated: scheduling_pace) async throws(RenderingError) -> Turn {
        let pace = scheduling_pace_resolve(stated)
        let timeout = Duration.seconds(Double(pace.timeout))
        let entered = now
        func attempt() throws(RenderingError) -> (turn: Turn?, delay: Duration)? {
            try RenderingError.checkCancellation()
            let left = unsafe scheduling_clock_remaining(scheduling_clock_of(queue), pace, entered, now)
            return left > 0 ? claim(pace, within: left) : nil
        }
        while let next = try attempt() {
            switch next.turn {
            case let turn?: return turn
            case nil: do { try await Task.sleep(for: next.delay, clock: .suspending) } catch { throw .cancelled }
            }
        }
        throw .renderTimedOut(timeout)
    }

    func commit(_ turn: Turn) throws(RenderingError) -> Turn {
        var claim = turn.claim
        let instant = now
        return switch unsafe scheduling_clock_commit(scheduling_clock_of(queue), turn.pace, instant, &claim) {
        case 0: throw .renderTimedOut(.seconds(Double(turn.pace.timeout)))
        default: Turn(pace: turn.pace, claim: claim, committed: instant)
        }
    }

    func land(_ turn: Turn, from start: TimeInterval, to end: TimeInterval, error: NSError?) -> FrameSchedule.Feedback {
        let instant = now
        var measured = start > 0 ? end - start : 0
        let occupied = unsafe scheduling_clock_occupied(scheduling_clock_of(queue), turn.committed, instant, &measured)
        unsafe scheduling_clock_land(scheduling_clock_of(queue), turn.pace, instant, turn.claim, occupied)
        return .init(start: measured > 0 ? start : 0, end: measured > 0 ? end : 0, error: error, occupied: occupied)
    }

    func leave(_ turn: Turn) { unsafe scheduling_clock_land(scheduling_clock_of(queue), turn.pace, turn.committed, turn.claim, 0) }
}
