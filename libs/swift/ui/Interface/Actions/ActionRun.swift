private import Algorithms
internal import AsyncAlgorithms
private import CasePathsCore
internal import Concurrency
public import Foundation
public import Observation
private import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum ActionConcurrencyPolicy: Hashable, CaseIterable, Codable, Sendable {
    case ignoreWhileRunning
    case restartLatest
    case cancelWhileRunning
}

@MainActor @Observable public final class ActionRun {
    @MainActor private final class Attempt {
        enum State {
            case running
            case stopping
            case superseded
        }

        let progress = ProgressManager(totalCount: nil)
        let owner: ObjectIdentifier?
        var state: State = .running

        init(_ owner: ObjectIdentifier?) { self.owner = owner }

        func perform<Output: Sendable, Failure: Error>(_ action: @MainActor (ProgressManager) async throws(Failure) -> Output) async -> Result<Output, Failure>? {
            let outcome: Result<Output, Failure>? = state == .running ? await Result { () async throws(Failure) in try await action(self.progress) } : nil
            return switch outcome {
            case .failure(let error)? where error is CancellationError || (error as? InterfaceError)?.is(\.cancelled) == true: nil
            case .success? where state != .running: nil
            default: outcome
            }
        }
    }

    public private(set) var progress: ProgressManager?
    public private(set) var failures = 0
    private var attempt: Attempt?
    private var ending: ExecutionState<any Error> = .idle

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var launches: OrderedDictionary<ObjectIdentifier, @MainActor () -> Bool> = [:]

    public init() {}

    isolated deinit { cancel(ownedBy: attempt?.owner) }

    public var execution: ExecutionState<any Error> { attempt.map { .running(progress: $0.progress.determinateFraction) } ?? ending }
    public var isRunning: Bool { attempt != nil }
    public var statusMessage: String? { attempt.map { $0.progress.latestStatusMessage } ?? ending[case: \.failed]?.localizedDescription }

    // --- [EXECUTION]

    @discardableResult public func start() -> Bool { launches.values.last?() ?? false }

    @discardableResult public func start<Output: Sendable, Failure: Error>(
        _ policy: ActionConcurrencyPolicy = .ignoreWhileRunning, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Output,
        onCompletion: @escaping @MainActor (Result<Output, Failure>?) -> Void
    ) -> Bool { start(policy, owner: nil, action: action, onCompletion: onCompletion) }

    func start<Output: Sendable, Failure: Error>(
        _ policy: ActionConcurrencyPolicy, owner: ObjectIdentifier?, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Output,
        onCompletion: @escaping @MainActor (Result<Output, Failure>?) -> Void
    ) -> Bool {
        switch (attempt, policy) {
        case (_?, .ignoreWhileRunning): return false
        case (_?, .cancelWhileRunning):
            cancel()
            return false
        case (nil, _), (_?, .restartLatest):
            let next = Attempt(owner)
            let previous = task.take()
            exchange(&attempt, with: next)?.state = .superseded
            progress = next.progress
            previous?.cancel()
            let launched = Task.immediate { @MainActor [weak self] in
                let answer = await next.perform(action)
                switch next.state {
                case .superseded: break
                case .running, .stopping:
                    self?.settle(answer)
                    onCompletion(answer)
                }
            }
            switch next.state {
            case .running where attempt === next: task = launched
            default: launched.cancel()
            }
            return true
        }
    }

    @discardableResult public func cancel() -> Bool {
        switch attempt {
        case let attempt? where attempt.state == .running:
            attempt.state = .stopping
            task.take()?.cancel()
            return true
        default: return false
        }
    }

    private func cancel(ownedBy owner: ObjectIdentifier?) {
        switch attempt?.owner {
        case let id? where id == owner: cancel()
        default: ()
        }
    }

    private func settle<Output: Sendable, Failure: Error>(_ outcome: Result<Output, Failure>?) {
        (attempt, task) = (nil, nil)
        (ending, failures) =
            switch outcome {
            case .success?: (.succeeded, failures)
            case .failure(let error)?: (.failed(error), failures + 1)
            case nil: (.idle, failures)
            }
    }

    // --- [OWNERSHIP]

    func attach(_ owner: ObjectIdentifier, action: @escaping @MainActor () -> Bool) { launches[owner] = action }

    func detach(_ owner: ObjectIdentifier) {
        launches.removeValue(forKey: owner)
        cancel(ownedBy: owner)
    }
}

extension ProgressManager.Properties {
    public enum StatusMessage: ProgressManager.Property, Sendable {
        public static var key: String { "Interface.statusMessage" }
        public static var defaultValue: String? { nil }
        public static var defaultSummary: [String?] { [] }

        public static func reduce(into summary: inout [String?], value: String?) { summary.append(value) }
        public static func merge(_ first: [String?], _ second: [String?]) -> [String?] { first + second }
        public static func finalSummary(_ parent: [String?], _ own: [String?]) -> [String?] { parent + own }
    }

    public var statusMessage: StatusMessage.Type { StatusMessage.self }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Double { var unitFraction: Self? { isFinite ? min(1, max(0, self)) : nil } }

extension ProgressManager {
    public var determinateFraction: Double? { isIndeterminate ? nil : fractionCompleted.unitFraction }
    public var latestStatusMessage: String? { summary(of: \.statusMessage).reversed().firstNonNil(\.self) }

    public func advance(over estimate: Duration, through fraction: Double = 0.85, steps: Int = 100, clock: some Clock<Duration> = SuspendingClock()) async {
        let units = max(1, steps)
        let interval = estimate / units
        let reached = (fraction.unitFraction ?? 0) * Double(units)
        let ticks = interval > .zero ? Int(exactly: reached.rounded()) ?? units : 0
        await AsyncTimerSequence(interval: interval, clock: clock).prefix(ticks).forEach { _ in setCounts { completed, total in (completed, total) = (completed + 1, units) } }
    }
}
