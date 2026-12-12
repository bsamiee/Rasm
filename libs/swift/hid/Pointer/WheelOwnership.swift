internal import AppKit
public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct WheelRoutingPolicy: Equatable, Sendable {
    public let momentumHandoff: Duration
    public let admitsOrphanChange: Bool

    public init(momentumHandoff: Duration = .milliseconds(100), admitsOrphanChange: Bool = true) {
        self.momentumHandoff = max(.zero, momentumHandoff)
        self.admitsOrphanChange = admitsOrphanChange
    }

    fileprivate func admitsMomentum(after previous: TimeInterval, at timestamp: TimeInterval) -> Bool {
        let parts = momentumHandoff.components
        let interval = Double(parts.seconds) + Double(parts.attoseconds) / 1e18
        return timestamp >= previous && timestamp - previous <= interval
    }
}

public enum WheelOwnership<Owner> {
    case idle
    case direct(Owner, timestamp: TimeInterval)
    case handoff(Owner, timestamp: TimeInterval)
    case momentum(Owner, timestamp: TimeInterval)

    // --- [STATE]

    public var owner: Owner? {
        switch self {
        case .idle: nil
        case .direct(let owner, _), .handoff(let owner, _), .momentum(let owner, _): owner
        }
    }

    public var isAwaitingMomentum: Bool {
        switch self {
        case .handoff: true
        case .idle, .direct, .momentum: false
        }
    }

    package func map<Other>(_ transform: (Owner) -> Other) -> WheelOwnership<Other> {
        switch self {
        case .idle: .idle
        case .direct(let owner, let timestamp): .direct(transform(owner), timestamp: timestamp)
        case .handoff(let owner, let timestamp): .handoff(transform(owner), timestamp: timestamp)
        case .momentum(let owner, let timestamp): .momentum(transform(owner), timestamp: timestamp)
        }
    }

    // --- [ROUTING]

    public func routing(
        _ timing: WheelTiming, policy: WheelRoutingPolicy = .init(), interrupt: (Owner) -> Void = { _ in }, admit: () -> Owner?
    ) -> (ownership: Self, owner: Owner?, startsSequence: Bool) {
        let now = timing.timestamp
        let active: Self =
            switch self {
            case .handoff(_, let previous) where now >= previous && !policy.admitsMomentum(after: previous, at: now): .idle
            default: self
            }
        switch (timing.stage, active) {
        case (_, _) where !now.isFinite: return (self, nil, false)
        case (.impulse, _):
            let owner = admit()
            return (active, owner, owner != nil)
        case (.begin, _), (.update, .idle):
            active.owner.map(interrupt)
            let canAdmit = timing.stage == .begin || (policy.admitsOrphanChange && timing.phase.contains(.changed))
            return (canAdmit ? admit() : nil).map { (.direct($0, timestamp: now), $0, true) } ?? (.idle, nil, false)
        case (.update, .direct(let owner, let previous)) where now >= previous: return (.direct(owner, timestamp: now), owner, false)
        case (.release, .direct(let owner, let previous)) where now >= previous: return (.handoff(owner, timestamp: now), owner, false)
        case (.cancel, .direct(let owner, let previous)) where now >= previous: return (.idle, owner, false)
        case (.momentumBegin, .direct(let owner, let previous)) where policy.admitsMomentum(after: previous, at: now), (.momentumBegin, .handoff(let owner, let previous)) where now >= previous,
            (.momentumUpdate, .handoff(let owner, let previous)) where now >= previous:
            return (.momentum(owner, timestamp: now), owner, false)
        case (.momentumUpdate, .momentum(let owner, let previous)) where now >= previous: return (.momentum(owner, timestamp: now), owner, false)
        case (.momentumEnd, .momentum(let owner, let previous)) where now >= previous, (.momentumCancel, .momentum(let owner, let previous)) where now >= previous,
            (.cancel, .handoff(let owner, let previous)) where now >= previous, (.momentumEnd, .handoff(let owner, let previous)) where now >= previous,
            (.momentumCancel, .handoff(let owner, let previous)) where now >= previous, (.momentumCancel, .direct(let owner, let previous)) where policy.admitsMomentum(after: previous, at: now):
            return (.idle, owner, false)
        default: return (active, nil, false)
        }
    }
}

extension WheelOwnership: Equatable where Owner: Equatable {}
extension WheelOwnership: Sendable where Owner: Sendable {}
