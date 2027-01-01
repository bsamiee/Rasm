private import DequeModule

// --- [TYPES] ---------------------------------------------------------------------------

public struct QueueDeadline<ID: Equatable & Sendable>: Sendable {
    public enum Verdict: Equatable, Sendable {
        case idle
        case waiting(Duration)
        case overdue(ID)
    }

    public let limit: Duration
    private var oldest: (id: ID, since: Duration)?
    private var waiting: Deque<ID> = []

    public init(limit: Duration) { self.limit = max(limit, .zero) }

    public mutating func added(_ id: ID, at now: Duration) {
        switch oldest {
        case nil: oldest = (id, now)
        case .some: waiting.append(id)
        }
    }

    public mutating func completed(_ id: ID, at now: Duration) {
        waiting.removeAll { $0 == id }
        oldest = oldest?.id == id ? waiting.popFirst().map { ($0, now) } : oldest
    }

    public func verdict(at now: Duration) -> Verdict {
        oldest.map { id, since in
            let remaining = limit - (now - since)
            return remaining > .zero ? .waiting(remaining) : .overdue(id)
        } ?? .idle
    }
}
