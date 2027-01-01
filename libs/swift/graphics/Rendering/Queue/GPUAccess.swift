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

    init(tolerance: Int = 1, window: Duration = .seconds(60), scheduler: Scheduler = .system) {
        self.tolerance = max(0, tolerance)
        self.window = max(.zero, window)
        self.scheduler = scheduler
    }

    func check() throws(RenderingError) {
        let (refusal, oldest) = state.withLock { held in (held.refusal ?? held.overdue.values.first, held.offenses.count > tolerance ? held.offenses.first : nil) }
        try refusal?.raise()
        let rest = oldest.map { offense in window - (max(scheduler.elapsed(), offense) - offense) } ?? .zero
        try RenderingError.require(rest <= .zero, .suspended(for: rest))
    }

    func record(_ fault: FrameSchedule.Fault?, following earlier: GPUFault?, for schedule: FrameSchedule, overdue: RenderingError?, at now: Duration) {
        func offends(_ reason: GPUFault?) -> Bool { reason == .timedOut || reason == .invalidAccess }
        let isNew = offends(fault?.reason) && !offends(earlier)
        state.withLock { held in
            held.overdue[ObjectIdentifier(schedule)] = overdue
            held.refusal = held.refusal ?? (fault?.reason == .refused ? fault?.failure : nil)
            let retained = min(held.offenses.count, tolerance) + 1
            held.offenses = isNew ? Array((held.offenses + [now]).sorted().suffix(retained)) : held.offenses
        }
    }
}

struct Scheduler: Sendable {
    static let system = {
        let start = SuspendingClock.now
        return Self(
            elapsed: { start.duration(to: .now) },
            after: { delay, action in
                let nanoseconds = Int(clamping: delay.attoseconds / Duration.nanoseconds(1).attoseconds)
                DispatchQueue.global(qos: .userInteractive).asyncAfter(deadline: .now() + .nanoseconds(nanoseconds), execute: action)
            })
    }()

    let elapsed: @Sendable () -> Duration
    let after: @Sendable (Duration, @escaping @Sendable () -> Void) -> Void
}
