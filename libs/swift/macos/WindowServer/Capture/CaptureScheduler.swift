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

public final class CaptureScheduler: Sendable {
    @MemberwiseInit(.public) public struct Policy: Hashable, Sendable {
        public var slowCheck: Duration = .milliseconds(500)
        public var checkLifetime: Duration = .seconds(5)
        public var slowCapture: Duration = .seconds(2)
        public var backoffFactor: Int = 2
        public var pause: ClosedRange<Duration> = .seconds(30) ... .seconds(600)
    }

    private enum Phase {
        case permission(Deferred<Void, WindowServerError>)
        case capture(Deferred<Void, WindowServerError>)
        case overdue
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
            case (_, .permission?), (_, .capture?), (_, nil): nil
            }
        }

        mutating func interrupt(_ pending: Deferred<Void, WindowServerError>, at now: Duration) -> (@Sendable () -> Void)? {
            let waiting: [Deferred<Void, WindowServerError>]? =
                switch phase {
                case .permission(let answer)? where answer === pending: [answer] + turns.dropFirst()
                case .capture(let turn)? where turn === pending: Array(turns.dropFirst())
                case .permission?, .capture?, .overdue?, nil: nil
                }
            return waiting.map { waiting -> @Sendable () -> Void in
                let next = cooldown.map { last in min(last.duration * max(1, policy.backoffFactor), policy.pause.upperBound) } ?? policy.pause.lowerBound
                turns.removeSubrange(1...)
                (phase, checkedAt, cooldown) = (.overdue, nil, (next, now + next))
                return { waiting.forEach { $0.resolve(with: .failure(.circuitOpen(retryAfter: next))) } }
            }
        }

        mutating func leave(_ turn: Deferred<Void, WindowServerError>) -> Deferred<Void, WindowServerError>? {
            switch turns.first {
            case let holder? where holder === turn:
                phase = nil
                turns.removeFirst()
                return turns.first
            case .some, nil:
                turns.removeAll { queued in queued === turn }
                return nil
            }
        }
    }

    public static let shared = CaptureScheduler()

    private let check: @Sendable () -> Void
    private let checks = DispatchSerialQueue(label: String(reflecting: CaptureScheduler.self))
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

    public func withCapture<Value>(_ capture: () async throws(WindowServerError) -> Value) async throws(WindowServerError) -> Value {
        let turn = try await acquire(reading: nil)
        let deadline = state.withLock { held in
            held.phase = .capture(turn)
            return elapsed() + held.policy.slowCapture
        }
        let watch = watch(turn, until: deadline)
        defer { watch.cancel() }
        let outcome = await Result(catching: capture)
        let failed = outcome.failure != nil
        let (refusal, following) = state.withLock { held in
            let now = elapsed()
            let expired = now >= deadline
            let refusal = expired ? held.interrupt(turn, at: now) : nil
            held.cooldown = expired && failed ? held.cooldown : nil
            return (refusal, held.leave(turn))
        }
        refusal?()
        following?.resolve()
        return try outcome.get()
    }

    public func shareableContent(excludingDesktopWindows: Bool = false, onScreenWindowsOnly: Bool = false) async throws(WindowServerError) -> SCShareableContent {
        let content = await Result { () async throws(WindowServerError) -> SCShareableContent in
            try await withCapture { () async throws(WindowServerError) -> SCShareableContent in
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
        let queued = try state.withLock { held throws(WindowServerError) -> Deferred<Void, WindowServerError>? in
            try held.refusal(at: elapsed())?.raise()
            held.turns.append(turn)
            return held.turns.count == 1 ? nil : turn
        }
        do throws(WindowServerError) {
            try await queued?.value()
            let started = elapsed()
            let deadline = state.withLock { held in
                let fresh = held.checkedAt.map { started - $0 < held.policy.checkLifetime } == true
                return fresh && missing == nil ? nil : started + held.policy.slowCheck
            }
            try WindowServerError.checkCancellation()
            try await ask(for: turn, until: deadline, reading: missing).get()
            try WindowServerError.checkCancellation()
            return turn
        } catch .circuitOpen(let delay) {
            try WindowServerError.checkCancellation()
            throw .circuitOpen(retryAfter: delay)
        } catch {
            leave(turn)
            try WindowServerError.checkCancellation()
            throw error
        }
    }

    private func ask(for turn: Deferred<Void, WindowServerError>, until deadline: Duration?, reading missing: (@Sendable () -> PrivacyError?)?) async -> Result<Void, WindowServerError> {
        switch deadline {
        case nil: .success(())
        case let deadline?: await answer(for: turn, until: deadline, reading: missing)
        }
    }

    private func answer(for turn: Deferred<Void, WindowServerError>, until deadline: Duration, reading missing: (@Sendable () -> PrivacyError?)?) async -> Result<Void, WindowServerError> {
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
            let reply = state.withLock { held -> (@Sendable () -> Void)? in
                let now = elapsed()
                switch held.phase {
                case .permission(let pending)? where pending === answer && now < deadline:
                    (held.phase, held.checkedAt) = (nil, now)
                    held.cooldown = missing == nil ? held.cooldown : nil
                    return { answer.resolve(with: outcome) }
                case .permission?, .capture?, .overdue?, nil:
                    let refusal = held.interrupt(answer, at: now)
                    _ = held.leave(turn)
                    return refusal
                }
            }
            reply?()
        }
        return await answer.wait()
    }

    // --- [QUEUE]

    private func watch(_ pending: Deferred<Void, WindowServerError>, until deadline: Duration) -> Task<Void, Never> {
        Task { [self] in
            do {
                try await sleepUntil(deadline)
                state.withLock { held in held.interrupt(pending, at: elapsed()) }?()
            } catch { () }
        }
    }

    private func leave(_ turn: Deferred<Void, WindowServerError>) { state.withLock { held in held.leave(turn) }?.resolve() }
}
