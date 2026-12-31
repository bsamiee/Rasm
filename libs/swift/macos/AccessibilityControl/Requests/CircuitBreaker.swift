// --- [TYPES] ---------------------------------------------------------------------------

struct CircuitBreaker: Sendable {
    let threshold: Int
    let cooldown: Duration
    private(set) var revision: UInt64 = 0
    private var failures = 0
    private var retryAt: ContinuousClock.Instant?

    init(threshold: Int, cooldown: Duration) { (self.threshold, self.cooldown) = (threshold, cooldown) }

    func refusal(at now: ContinuousClock.Instant) -> AccessibilityError? { retryAt.flatMap { now < $0 ? .circuitOpen(retryAfter: now.duration(to: $0)) : nil } }

    mutating func fail(at now: ContinuousClock.Instant) {
        revision &+= 1
        switch failures + 1 {
        case _ where refusal(at: now) != nil: ()
        case let count where count < threshold: failures = count
        default: (failures, retryAt) = (0, now.advanced(by: cooldown))
        }
    }

    mutating func recover(since observed: UInt64?) { (failures, retryAt) = observed == revision ? (0, nil) : (failures, retryAt) }
}
