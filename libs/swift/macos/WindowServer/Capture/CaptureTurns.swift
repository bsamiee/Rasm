internal import Concurrency
internal import Dispatch
internal import Encoding
internal import MacOSSPI
internal import MemberwiseInit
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

    private struct State {
        var policy: Policy
        var turns: [Deferred<Void, WindowServerError>] = []
        var isOverdue = false
        var checkedAt: Duration?
        var pause: Duration?
        var resumesAt = Duration.zero

        func refusal(at now: Duration) -> WindowServerError? {
            switch (resumesAt - now, isOverdue) {
            case (let rest, _) where rest > .zero: .circuitOpen(retryAfter: rest)
            case (_, true): .circuitOpen(retryAfter: policy.pause.lowerBound)
            case (_, false): nil
            }
        }

        mutating func interrupt(_ turn: Deferred<Void, WindowServerError>, at now: Duration) -> [Deferred<Void, WindowServerError>] {
            switch turns.first === turn && !isOverdue {
            case false: return []
            case true:
                let next = pause.map { last in min(last * 2, policy.pause.upperBound) } ?? policy.pause.lowerBound
                let waiting = Array(turns.dropFirst())
                (turns, isOverdue, checkedAt, pause, resumesAt) = ([turn], true, nil, next, now + next)
                return waiting
            }
        }

        mutating func leave(_ turn: Deferred<Void, WindowServerError>) -> Deferred<Void, WindowServerError>? {
            isOverdue = isOverdue && turns.first !== turn
            turns.removeAll { queued in queued === turn }
            return turns.first
        }
    }

    public static let shared = CaptureTurns()

    private let check: @Sendable () -> Void
    private let checks = DispatchSerialQueue(label: String(reflecting: CaptureTurns.self))
    private let elapsed: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async throws(any Error) -> Void
    private let state: Mutex<State>

    public init(policy: Policy = Policy(), clock: some Clock<Duration> = SuspendingClock(), check: (@Sendable () -> Void)? = nil) {
        let start = clock.now
        self.check = check ?? Self.askForPermission
        elapsed = { start.duration(to: clock.now) }
        sleep = { duration in try await clock.sleep(for: duration) }
        state = Mutex(State(policy: policy))
    }

    public var policy: Policy {
        get { state.withLock(\.policy) }
        set { state.withLock { held in held.policy = newValue } }
    }

    public func take<Value>(_ capture: () async throws(WindowServerError) -> Value) async throws(WindowServerError) -> Value {
        let turn = Deferred<Void, WindowServerError>()
        let (refusal, holder) = state.withLock { held in
            let refusal = held.refusal(at: elapsed())
            held.turns += refusal == nil ? [turn] : []
            return (refusal, held.turns.first)
        }
        switch refusal {
        case let refusal?: throw refusal
        case nil: holder?.resolve()
        }
        switch await turn.outcome() {
        case .success?: try await confirm(turn)
        case .failure(let refusal)?: throw refusal
        case nil:
            leave(turn)
            throw .cancelled
        }
        let (started, limit) = (elapsed(), policy.slowCapture)
        let watch = watch(turn, for: limit) { _ in }
        let outcome = await Result(catching: capture)
        watch.cancel()
        switch (outcome, elapsed() - started < limit) {
        case (.success, _), (.failure, true): state.withLock { held in (held.pause, held.resumesAt) = (nil, .zero) }
        case (.failure, false): interrupt(turn)
        }
        leave(turn)
        return try outcome.get()
    }

    public func shareableContent(excludingDesktopWindows: Bool = false, onScreenWindowsOnly: Bool = false) async throws(WindowServerError) -> SCShareableContent {
        try WindowServerError.checkCancellation()
        let content = await Result { () async throws(WindowServerError) -> SCShareableContent in
            try await take { () async throws(WindowServerError) -> SCShareableContent in
                try await WindowServerError.catching { try await SCShareableContent.excludingDesktopWindows(excludingDesktopWindows, onScreenWindowsOnly: onScreenWindowsOnly) }
            }
        }
        try WindowServerError.checkCancellation()
        return try content.get()
    }

    // --- [PERMISSION]

    private static func askForPermission() { if #_hasSymbol(TCCAccessPreflight) { _ = tcc_service_identifier.screen_capture.name.map { service in TCCAccessPreflight(service, nil) } } }

    private func ask(for turn: Deferred<Void, WindowServerError>, since started: Duration, within limit: Duration) async -> Result<Void, WindowServerError>? {
        let answer = Deferred<Void, WindowServerError>()
        let watch = watch(turn, for: limit) { refusal in answer.resolve(with: .failure(refusal)) }
        checks.async { [self] in
            check()
            watch.cancel()
            let now = elapsed()
            let outcome: Result<Void, WindowServerError> = now - started < limit ? .success(()) : .failure(interrupt(turn))
            switch (outcome, answer.resolve(with: outcome)) {
            case (.success, true): state.withLock { held in held.checkedAt = now }
            case (.success, false), (.failure, _): leave(turn)
            }
        }
        return await withTaskCancellationShield(operation: { await answer.outcome() })
    }

    private func confirm(_ turn: Deferred<Void, WindowServerError>) async throws(WindowServerError) {
        let started = elapsed()
        let (limit, isFresh) = state.withLock { held in (held.policy.slowCheck, held.checkedAt.map { at in started - at < held.policy.checkLifetime } == true) }
        switch isFresh ? .success(()) : await ask(for: turn, since: started, within: limit) {
        case .success? where !Task.isCancelled: ()
        case .failure(let refusal)?: throw refusal
        case .success?, nil:
            leave(turn)
            throw .cancelled
        }
    }

    // --- [TURNS]

    private func watch(_ turn: Deferred<Void, WindowServerError>, for limit: Duration, overdue: @escaping @Sendable (WindowServerError) -> Void) -> Task<Void, Never> {
        Task { [self] in
            switch await Result(catching: { () async throws(any Error) in try await sleep(limit) }) {
            case .success where !Task.isCancelled: overdue(interrupt(turn))
            case .success, .failure: ()
            }
        }
    }

    @discardableResult private func interrupt(_ turn: Deferred<Void, WindowServerError>) -> WindowServerError {
        let now = elapsed()
        let (waiting, refusal) = state.withLock { held in
            let waiting = held.interrupt(turn, at: now)
            return (waiting, WindowServerError.circuitOpen(retryAfter: held.resumesAt - now))
        }
        waiting.forEach { turn in turn.resolve(with: .failure(refusal)) }
        return refusal
    }

    private func leave(_ turn: Deferred<Void, WindowServerError>) { state.withLock { held in held.leave(turn) }?.resolve() }
}
