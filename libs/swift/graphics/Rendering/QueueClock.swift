internal import Foundation
@unsafe @preconcurrency internal import Metal
internal import SchedulingLayout

// --- [TYPES] ---------------------------------------------------------------------------

struct QueueClock: Sendable {
    struct Turn: Sendable {
        fileprivate let pace: scheduling_pace
        fileprivate var claim: Int64 = 0

        init(_ pace: scheduling_pace) { self.pace = scheduling_pace_resolve(pace) }
    }

    let queue: any MTL4CommandQueue

    private var now: Int64 { Int64(clamping: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) }

    func enter(_ pace: scheduling_pace) async throws(RenderingError) -> Turn {
        var turn = Turn(pace)
        let wait = unsafe scheduling_clock_enter(scheduling_clock_of(queue), turn.pace, now, &turn.claim)
        switch wait {
        case 0: return turn
        default:
            do { try await Task.sleep(for: .seconds(wait)) } catch { throw .cancelled }
            return try await enter(pace)
        }
    }

    func commit(_ turn: Turn) -> Turn {
        var held = turn
        switch unsafe scheduling_clock_commit(scheduling_clock_of(queue), held.pace, now, &held.claim) {
        case 0:
            var unclaimed = Turn(scheduling_pace.frame)
            _ = unsafe scheduling_clock_commit(scheduling_clock_of(queue), unclaimed.pace, now, &unclaimed.claim)
            return unclaimed
        default: return held
        }
    }

    func land(_ turn: Turn, after seconds: TimeInterval) { unsafe scheduling_clock_land(scheduling_clock_of(queue), turn.pace, now, turn.claim, seconds) }

    func leave(_ turn: Turn) { unsafe scheduling_clock_land(scheduling_clock_of(queue), turn.pace, 0, turn.claim, 0) }
}
