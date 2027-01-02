public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

@MainActor public final class HoverSession {
    @MainActor public final class Hold {
        private let session: HoverSession
        private let lifetime: UInt64

        fileprivate init(_ session: HoverSession) {
            (self.session, lifetime) = (session, session.lifetime)
            session.activation = session.activation.opened
        }

        isolated deinit { session.activation = lifetime == session.lifetime ? session.activation.closed(at: session.now(), grace: session.grace) : session.activation }
    }

    public var grace: Duration
    private var activation = HoverActivation.idle
    private var lifetime: UInt64 = 0

    private let now: @MainActor () -> ContinuousClock.Instant

    public init(grace: Duration = .milliseconds(400), now: @escaping @MainActor () -> ContinuousClock.Instant = { .now }) { (self.grace, self.now) = (grace, now) }

    public func dwell(_ dwell: HoverDwell) -> HoverDwell { activation.dwell(dwell, at: now()) }
    public func hold() -> Hold { Hold(self) }
    public func reset() { reset(interrupted: true) }

    func reset(interrupted: Bool) { (activation, lifetime) = interrupted ? (.idle, lifetime &+ 1) : (activation, lifetime) }
}

enum HoverActivation: Equatable, Sendable {
    case idle
    case open(Int)
    case gracePeriod(until: ContinuousClock.Instant)

    var opened: Self {
        switch self {
        case .open(let count): .open(count + 1)
        case .idle, .gracePeriod: .open(1)
        }
    }

    func closed(at now: ContinuousClock.Instant, grace: Duration) -> Self {
        switch self {
        case .open(let count) where count > 1: .open(count - 1)
        case .open: .gracePeriod(until: now + grace)
        case .idle, .gracePeriod: self
        }
    }

    func dwell(_ dwell: HoverDwell, at now: ContinuousClock.Instant) -> HoverDwell {
        switch self {
        case .gracePeriod(let end) where now >= end: dwell
        case .open, .gracePeriod: HoverDwell(exitDelay: dwell.exitDelay)
        case .idle: dwell
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var hoverSession: HoverSession? }
