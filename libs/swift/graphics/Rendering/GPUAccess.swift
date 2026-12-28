private import Dispatch
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

struct Scheduler: Sendable {
    let elapsed: @Sendable () -> Duration
    let after: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void

    static let system = {
        let start = SuspendingClock.now
        return Self(
            elapsed: { start.duration(to: .now) },
            after: { delay, action in DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .nanoseconds(Int(delay / .nanoseconds(1))), execute: action) })
    }()
}

package final class GPUAccess: Sendable {
    private struct State {
        var refusal: RenderingError?
        var overdue: [ObjectIdentifier: RenderingError] = [:]
        var offenses: [Duration] = []
    }

    package static let process = GPUAccess()

    let scheduler: Scheduler
    private let tolerance: Int
    private let window: Duration
    private let state = Mutex(State())

    init(tolerance: Int = 1, window: Duration = .seconds(60), scheduler: Scheduler = .system) { (self.tolerance, self.window, self.scheduler) = (tolerance, window, scheduler) }

    func check() throws(RenderingError) {
        let now = scheduler.elapsed()
        let failure = state.withLock { held in
            held.offenses.removeAll { now - $0 >= window }
            let rest = held.offenses.count > tolerance ? held.offenses.first.map { RenderingError.suspended(for: window - (now - $0)) } : nil
            return held.refusal ?? held.overdue.values.first ?? rest
        }
        switch failure {
        case let failure?: throw failure
        case nil: ()
        }
    }

    func record(_ fault: FrameSchedule.Fault?, following earlier: GPUFault?, for schedule: FrameSchedule, overdue: RenderingError?, at now: Duration) {
        state.withLock { held in
            held.overdue[ObjectIdentifier(schedule)] = overdue
            switch (fault?.reason, earlier) {
            case (.refused?, _): held.refusal = held.refusal ?? fault?.failure
            case (.timedOut?, nil), (.timedOut?, .displaced?), (.invalidAccess?, nil), (.invalidAccess?, .displaced?): held.offenses.append(now)
            default: ()
            }
        }
    }
}
