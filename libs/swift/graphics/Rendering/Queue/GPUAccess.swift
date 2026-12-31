private import Dispatch
internal import Encoding
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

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
        try state.withLock { held in
            held.offenses.removeAll { offense in now - offense >= window }
            let rest = held.offenses.count > tolerance ? held.offenses.first.map { offense in RenderingError.suspended(for: window - (now - offense)) } : nil
            return held.refusal ?? held.overdue.values.first ?? rest
        }?.raise()
    }

    func record(_ fault: FrameSchedule.Fault?, following earlier: GPUFault?, for schedule: FrameSchedule, overdue: RenderingError?, at now: Duration) {
        func offends(_ reason: GPUFault?) -> Bool { reason == .timedOut || reason == .invalidAccess }
        let isNew = offends(fault?.reason) && !offends(earlier)
        state.withLock { held in
            held.overdue[ObjectIdentifier(schedule)] = overdue
            held.refusal = held.refusal ?? (fault?.reason == .refused ? fault?.failure : nil)
            held.offenses = isNew ? Array((held.offenses + [now]).sorted().suffix(tolerance + 1)) : held.offenses
        }
    }
}

struct Scheduler: Sendable {
    static let system = {
        let start = SuspendingClock.now
        return Self(
            elapsed: { start.duration(to: .now) },
            after: { delay, action in DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .nanoseconds(Int(clamping: delay.attoseconds / 1_000_000_000)), execute: action) })
    }()

    let elapsed: @Sendable () -> Duration
    let after: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
}
