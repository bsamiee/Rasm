// --- [TYPES] ---------------------------------------------------------------------------

public struct QueueDeadline<ID: Equatable & Sendable>: Sendable {
    public enum Verdict: Equatable, Sendable {
        case idle
        case waiting(Duration)
        case overdue(ID)
    }

    public let limit: Duration
    private var pending: [ID] = []
    private var oldestSince = Duration.zero

    public init(limit: Duration) { self.limit = max(limit, .zero) }

    public mutating func added(_ id: ID, at now: Duration) {
        oldestSince = pending.isEmpty ? now : oldestSince
        pending.append(id)
    }

    public mutating func completed(_ id: ID, at now: Duration) {
        oldestSince = pending.first == id ? now : oldestSince
        pending.removeAll { $0 == id }
    }

    public func verdict(at now: Duration) -> Verdict {
        let remaining = limit - (now - oldestSince)
        return pending.first.map { oldest in remaining > .zero ? .waiting(remaining) : .overdue(oldest) } ?? .idle
    }
}
