public import SwiftUI

// --- [TYPES] ---------------------------------------------------------------------------

enum HoverWarmth: Equatable, Sendable {
    case cold
    case open(Int)
    case cooling(until: ContinuousClock.Instant)

    var opened: Self {
        switch self {
        case .open(let count): .open(count + 1)
        case .cold, .cooling: .open(1)
        }
    }

    func closed(at now: ContinuousClock.Instant, grace: Duration) -> Self {
        switch self {
        case .open(let count) where count > 1: .open(count - 1)
        case .open: .cooling(until: now + grace)
        case .cold, .cooling: self
        }
    }

    func dwell(_ dwell: HoverDwell, at now: ContinuousClock.Instant) -> HoverDwell {
        switch self {
        case .cooling(let end) where now >= end: dwell
        case .open, .cooling: HoverDwell(enterDelay: .zero, exitDelay: dwell.exitDelay)
        case .cold: dwell
        }
    }
}

@MainActor public final class HoverSession {
    @MainActor public final class Hold {
        private let session: HoverSession

        fileprivate init(_ session: HoverSession) {
            self.session = session
            session.warmth = session.warmth.opened
        }

        isolated deinit { session.warmth = session.warmth.closed(at: .now, grace: session.grace) }
    }

    public var grace: Duration
    fileprivate var warmth = HoverWarmth.cold

    public init(grace: Duration = .milliseconds(400)) { self.grace = grace }

    public func dwell(_ dwell: HoverDwell) -> HoverDwell { warmth.dwell(dwell, at: .now) }

    public func hold() -> Hold { Hold(self) }

    public func reset() { warmth = .cold }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension EnvironmentValues { @Entry public var hoverSession: HoverSession? }
