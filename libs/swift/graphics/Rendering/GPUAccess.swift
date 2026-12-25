internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

final class GPUAccess: Sendable {
    private struct State {
        var refusal: RenderingError?
        var offenses: [Duration] = []
    }

    static let process = GPUAccess()

    private let tolerance: Int
    private let window: Duration
    private let elapsed: @Sendable () -> Duration
    private let state = Mutex(State())

    init(tolerance: Int = 1, window: Duration = .seconds(60), clock: some Clock<Duration> = SuspendingClock()) {
        let start = clock.now
        (self.tolerance, self.window, elapsed) = (tolerance, window, { start.duration(to: clock.now) })
    }

    func check() throws(RenderingError) {
        let now = elapsed()
        let failure = state.withLock { held in
            held.offenses.removeAll { now - $0 >= window }
            let rest = held.offenses.count > tolerance ? held.offenses.first.map { RenderingError.suspended(for: window - (now - $0)) } : nil
            return held.refusal ?? rest
        }
        switch failure {
        case let failure?: throw failure
        case nil: ()
        }
    }

    func record(_ failure: RenderingError?, following earlier: GPUFault? = nil) {
        let now = elapsed()
        state.withLock { held in
            switch (failure?.gpuFault, earlier) {
            case (.refused?, _): held.refusal = held.refusal ?? failure
            case (.timedOut?, nil), (.timedOut?, .displaced?), (.invalidAccess?, nil), (.invalidAccess?, .displaced?): held.offenses.append(now)
            default: ()
            }
        }
    }
}
