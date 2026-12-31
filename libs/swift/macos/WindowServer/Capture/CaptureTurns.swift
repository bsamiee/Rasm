internal import Concurrency
internal import CoreGraphics
internal import DequeModule
internal import Dispatch
internal import Encoding
internal import MemberwiseInit
package import Privacy
@unsafe @preconcurrency public import ScreenCaptureKit
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

public final class CaptureTurns: Sendable {
    @MemberwiseInit(.public) public struct Policy: Hashable, Sendable {
        public var slowCheck: Duration = .milliseconds(500)
        public var checkLifetime: Duration = .seconds(5)
        public var slowCapture: Duration = .seconds(2)
        public var pause: ClosedRange<Duration> = .seconds(30) ... .seconds(600)
    }

    private enum Phase {
        case permission(Deferred<Void, WindowServerError>)
        case capture(Deferred<Void, WindowServerError>)
        case overdue
    }

    private struct Reply {
        let recipients: [Deferred<Void, WindowServerError>]
        let outcome: Result<Void, WindowServerError>

        func send() { recipients.forEach { recipient in recipient.resolve(with: outcome) } }
    }

    private struct State {
        var policy: Policy
        var turns: Deque<Deferred<Void, WindowServerError>> = []
        var phase: Phase?
        var checkedAt: Duration?
        var cooldown: (duration: Duration, until: Duration)?

        func refusal(at now: Duration) -> WindowServerError? {
            switch (cooldown.map { $0.until - now }, phase) {
            case (let rest?, _) where rest > .zero: .circuitOpen(retryAfter: rest)
            case (_, .overdue?): .circuitOpen(retryAfter: policy.pause.lowerBound)
            default: nil
            }
        }

        mutating func interrupt(_ pending: Deferred<Void, WindowServerError>, at now: Duration) -> Reply? {
            let waiting: [Deferred<Void, WindowServerError>]
            switch phase {
            case .permission(let answer)? where answer === pending: waiting = [answer] + turns.dropFirst()
            case .capture(let turn)? where turn === pending: waiting = Array(turns.dropFirst())
            default: return nil
            }
            let next = cooldown.map { last in min(last.duration * 2, policy.pause.upperBound) } ?? policy.pause.lowerBound
            turns.removeSubrange(1...)
            (phase, checkedAt, cooldown) = (.overdue, nil, (next, now + next))
            return Reply(recipients: waiting, outcome: .failure(.circuitOpen(retryAfter: next)))
        }

        mutating func leave(_ turn: Deferred<Void, WindowServerError>) -> Deferred<Void, WindowServerError>? {
            switch turns.first {
            case let holder? where holder === turn:
                phase = nil
                turns.removeFirst()
                return turns.first
            default:
                turns.removeAll { queued in queued === turn }
                return nil
            }
        }
    }

    public static let shared = CaptureTurns()

    private let check: @Sendable () -> Void
    private let checks = DispatchSerialQueue(label: String(reflecting: CaptureTurns.self))
    private let elapsed: @Sendable () -> Duration
    private let sleepUntil: @Sendable (Duration) async throws(any Error) -> Void
    private let state: Mutex<State>

    public init(policy: Policy = Policy(), clock: some Clock<Duration> = SuspendingClock(), check: (@Sendable () -> Void)? = nil) {
        let start = clock.now
        self.check = check ?? { _ = CGPreflightScreenCaptureAccess() }
        elapsed = { start.duration(to: clock.now) }
        sleepUntil = { deadline in try await clock.sleep(until: start.advanced(by: deadline), tolerance: nil) }
        state = Mutex(State(policy: policy))
    }

    public var policy: Policy {
        get { state.withLock(\.policy) }
        set { state.withLock { held in held.policy = newValue } }
    }

    // --- [REQUESTS]

    public func take<Value>(_ capture: () async throws(WindowServerError) -> Value) async throws(WindowServerError) -> Value {
        let turn = try await acquire(reading: nil)
        let deadline = state.withLock { held in
            held.phase = .capture(turn)
            return elapsed() + held.policy.slowCapture
        }
        let watch = watch(turn, until: deadline)
        defer { watch.cancel() }
        let outcome = await Result(catching: capture)
        let (refusal, following) = state.withLock { held -> (Reply?, Deferred<Void, WindowServerError>?) in
            let now = elapsed()
            let expired = now >= deadline
            let refusal = expired ? held.interrupt(turn, at: now) : nil
            held.cooldown =
                switch outcome {
                case .failure where expired: held.cooldown
                case .success, .failure: nil
                }
            return (refusal, held.leave(turn))
        }
        refusal?.send()
        following?.resolve()
        return try outcome.get()
    }

    public func shareableContent(excludingDesktopWindows: Bool = false, onScreenWindowsOnly: Bool = false) async throws(WindowServerError) -> SCShareableContent {
        let content = await Result { () async throws(WindowServerError) -> SCShareableContent in
            try await take { () async throws(WindowServerError) -> SCShareableContent in
                try await WindowServerError.catching { try await SCShareableContent.excludingDesktopWindows(excludingDesktopWindows, onScreenWindowsOnly: onScreenWindowsOnly) }
            }
        }
        try WindowServerError.checkCancellation()
        return try content.get()
    }

    // --- [PERMISSION]

    package func requireAccess(reading missing: @escaping @Sendable () -> PrivacyError? = { Permission.screenCapture.missing }) async throws(WindowServerError) {
        leave(try await acquire(reading: missing))
    }

    private func acquire(reading missing: (@Sendable () -> PrivacyError?)?) async throws(WindowServerError) -> Deferred<Void, WindowServerError> {
        try WindowServerError.checkCancellation()
        let turn = Deferred<Void, WindowServerError>()
        try state.withLock { held throws(WindowServerError) -> Deferred<Void, WindowServerError>? in
            switch held.refusal(at: elapsed()) {
            case let refusal?: throw refusal
            case nil:
                held.turns.append(turn)
                return held.turns.count == 1 ? turn : nil
            }
        }?.resolve()
        switch await turn.outcome() {
        case .success?: ()
        case .failure(let refusal)?: throw refusal
        case nil:
            leave(turn)
            throw .cancelled
        }
        let started = elapsed()
        let (deadline, isFresh) = state.withLock { held in (started + held.policy.slowCheck, held.checkedAt.map { at in started - at < held.policy.checkLifetime } == true) }
        let answer: Result<Void, WindowServerError> =
            switch (Task.isCancelled, isFresh && missing == nil) {
            case (true, _): .failure(.cancelled)
            case (false, true): .success(())
            case (false, false): await ask(for: turn, until: deadline, reading: missing)
            }
        switch answer {
        case .success where !Task.isCancelled: return turn
        case .failure(let refusal):
            switch refusal {
            case .privacy, .cancelled: leave(turn)
            default: break
            }
            try WindowServerError.checkCancellation()
            throw refusal
        case .success:
            leave(turn)
            throw .cancelled
        }
    }

    private func ask(for turn: Deferred<Void, WindowServerError>, until deadline: Duration, reading missing: (@Sendable () -> PrivacyError?)?) async -> Result<Void, WindowServerError> {
        let answer = Deferred<Void, WindowServerError>()
        state.withLock { held in held.phase = .permission(answer) }
        let watch = watch(answer, until: deadline)
        checks.async { [self] in
            defer { watch.cancel() }
            let outcome: Result<Void, WindowServerError> =
                switch missing {
                case let read?: read().map { .failure(.privacy($0)) } ?? .success(())
                case nil: .success(check())
                }
            let (reply, following) = state.withLock { held -> (Reply?, Deferred<Void, WindowServerError>?) in
                let now = elapsed()
                switch held.phase {
                case .permission(let pending)? where pending === answer && now < deadline:
                    (held.phase, held.checkedAt) = (nil, now)
                    held.cooldown = missing == nil ? held.cooldown : nil
                    return (Reply(recipients: [answer], outcome: outcome), nil)
                default:
                    let refusal = held.interrupt(answer, at: now)
                    return (refusal, held.leave(turn))
                }
            }
            reply?.send()
            following?.resolve()
        }
        return await answer.wait()
    }

    // --- [QUEUE]

    private func watch(_ pending: Deferred<Void, WindowServerError>, until deadline: Duration) -> Task<Void, Never> {
        Task { [self] in
            do {
                try await sleepUntil(deadline)
                state.withLock { held in held.interrupt(pending, at: elapsed()) }?.send()
            } catch { () }
        }
    }

    private func leave(_ turn: Deferred<Void, WindowServerError>) { state.withLock { held in held.leave(turn) }?.resolve() }
}
