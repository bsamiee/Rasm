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

    let queue: any MTL4CommandQueue

    private var now: Int64 { Int64(clamping: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) }

    func claim(_ pace: scheduling_pace) -> (turn: Turn?, delay: Duration) {
        var claim: Int64 = 0
        let instant = now
        let wait = unsafe scheduling_clock_enter(scheduling_clock_of(queue), pace, instant, &claim)
        let committed = wait == 0 && (unsafe scheduling_clock_commit(scheduling_clock_of(queue), pace, instant, &claim) != 0)
        let longest = Double(max(pace.command, scheduling_pace.shared.command))
        let interval = wait > 0 ? min(wait, longest) : longest
        return (committed ? Turn(pace: pace, claim: claim, committed: instant) : nil, .seconds(interval))
    }

    func enter(_ stated: scheduling_pace) async throws(RenderingError) -> Turn {
        let pace = scheduling_pace_resolve(stated)
        let timeout = Duration.seconds(Double(pace.timeout))
        let entered = now
        func attempt() throws(RenderingError) -> (turn: Turn?, delay: Duration)? {
            try RenderingError.checkCancellation()
            let left = unsafe scheduling_clock_remaining(scheduling_clock_of(queue), pace, entered, now)
            return left > 0 ? claim(pace) : nil
        }
        while let next = try attempt() {
            switch next.turn {
            case let turn?: return turn
            case nil: do { try await Task.sleep(for: next.delay) } catch { throw .cancelled }
            }
        }
        throw .renderTimedOut(timeout)
    }

    func renew(_ turn: Turn) throws(RenderingError) -> Turn {
        var claim = turn.claim
        let instant = now
        return switch unsafe scheduling_clock_commit(scheduling_clock_of(queue), turn.pace, instant, &claim) {
        case 0: throw .renderTimedOut(.seconds(Double(turn.pace.timeout)))
        default: Turn(pace: turn.pace, claim: claim, committed: instant)
        }
    }

    func land(_ turn: Turn, after seconds: TimeInterval) { unsafe scheduling_clock_land(scheduling_clock_of(queue), turn.pace, now, turn.claim, seconds) }

    func leave(_ turn: Turn) { unsafe scheduling_clock_land(scheduling_clock_of(queue), turn.pace, turn.committed, turn.claim, 0) }
}
