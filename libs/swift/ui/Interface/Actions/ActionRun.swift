private import Algorithms
internal import AsyncAlgorithms
private import CasePathsCore
internal import Concurrency
public import Foundation
public import Observation
private import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public enum ActionConcurrencyPolicy: Hashable, CaseIterable, Sendable {
    case ignoreWhileRunning
    case restartLatest
    case cancelWhileRunning
}

@MainActor @Observable public final class ActionRun {
    @MainActor private final class Attempt {
        private enum Stage {
            case launching
            case running(Task<Void, Never>)
            case stopping
        }

        let progress = ProgressManager(totalCount: nil)
        var run: ActionRun?
        private var stage: Stage = .launching

        init(of run: ActionRun) { self.run = run }

        private var isStopping: Bool {
            switch stage {
            case .stopping: true
            case .launching, .running: false
            }
        }

        func launch<Output: Sendable, Failure: Error>(
            _ action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Output, onCompletion: @escaping @MainActor (Result<Output, Failure>?) -> Void
        ) {
            let task = Task.immediate { @MainActor in
                let outcome: Result<Output, Failure>? = isStopping ? nil : await Result { () async throws(Failure) in try await action(progress) }
                run?.settle(answer(to: outcome), onCompletion: onCompletion)
            }
            switch stage {
            case .launching, .running: stage = .running(task)
            case .stopping: task.cancel()
            }
        }

        func cancel() -> Bool {
            switch exchange(&stage, with: .stopping) {
            case .launching: return true
            case .running(let task):
                task.cancel()
                return true
            case .stopping: return false
            }
        }

        private func answer<Output, Failure: Error>(to outcome: Result<Output, Failure>?) -> Result<Output, Failure>? {
            switch outcome {
            case .failure(let failure)? where failure is CancellationError || (failure as? InterfaceError)?.is(\.cancelled) == true: nil
            case .success? where isStopping: nil
            case .success?, .failure?, nil: outcome
            }
        }
    }

    public private(set) var progress: ProgressManager?
    public private(set) var failures = 0
    private var attempt: Attempt?
    private var ending: ExecutionState<any Error> = .idle
    @ObservationIgnored private var launches: OrderedDictionary<ObjectIdentifier, @MainActor () -> Bool> = [:]
    @ObservationIgnored private var owned: [ObjectIdentifier: Attempt] = [:]

    public init() {}

    public var execution: ExecutionState<any Error> { attempt.map { .running(progress: $0.progress.determinateFraction) } ?? ending }

    public var isRunning: Bool { attempt != nil }

    public var statusMessage: String? { attempt.map { $0.progress.latestStatusMessage } ?? ending[case: \.failed]?.localizedDescription }

    // --- [EXECUTION]

    @discardableResult public func start() -> Bool { launches.values.last?() ?? false }

    @discardableResult public func start<Failure: Error>(
        _ policy: ActionConcurrencyPolicy = .ignoreWhileRunning, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void,
        onCompletion: @escaping @MainActor (Result<Void, Failure>?) -> Void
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
            let next = Attempt(of: self)
            let previous = exchange(&attempt, with: next)
            (progress, owned) = (next.progress, owner.map { [$0: next] } ?? [:])
            previous?.run = nil
            _ = previous?.cancel()
            next.launch(action, onCompletion: onCompletion)
            return true
        }
    }

    @discardableResult public func cancel() -> Bool { attempt?.cancel() ?? false }

    private func settle<Output: Sendable, Failure: Error>(_ outcome: Result<Output, Failure>?, onCompletion: @MainActor (Result<Output, Failure>?) -> Void) {
        exchange(&attempt, with: nil)?.run = nil
        (ending, failures) =
            switch outcome {
            case .success?: (.succeeded, failures)
            case .failure(let failure)?: (.failed(failure), failures + 1)
            case nil: (.idle, failures)
            }
        onCompletion(outcome)
    }

    // --- [OWNERSHIP]

    func attach(_ owner: ObjectIdentifier, action: @escaping @MainActor () -> Bool) { launches[owner] = action }

    func detach(_ owner: ObjectIdentifier) {
        launches.removeValue(forKey: owner)
        _ = owned.removeValue(forKey: owner)?.cancel()
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProgressManager {
    public var determinateFraction: Double? { isIndeterminate || !fractionCompleted.isFinite ? nil : min(1, max(0, fractionCompleted)) }

    public var latestStatusMessage: String? { summary(of: \.statusMessage).reversed().firstNonNil(\.self) }

    public func advance(over estimate: Duration, through fraction: Double = 0.85, steps: Int = 100, clock: some Clock<Duration> = SuspendingClock()) async {
        let units = max(1, steps)
        let interval = estimate / units
        let reached = fraction.isFinite ? min(1, max(0, fraction)) * Double(units) : 0
        let ticks = interval > .zero ? Int(exactly: reached.rounded()) ?? units : 0
        await AsyncTimerSequence(interval: interval, clock: clock).prefix(ticks).forEach { _ in setCounts { completed, total in (completed, total) = (completed + 1, units) } }
    }
}

extension ProgressManager.Properties {
    public var statusMessage: StatusMessage.Type { StatusMessage.self }

    public enum StatusMessage: ProgressManager.Property, Sendable {
        public static var key: String { "Interface.statusMessage" }
        public static var defaultValue: String? { nil }
        public static var defaultSummary: [String?] { [] }

        public static func reduce(into summary: inout [String?], value: String?) { summary.append(value) }

        public static func merge(_ first: [String?], _ second: [String?]) -> [String?] { first + second }

        public static func finalSummary(_ parent: [String?], _ own: [String?]) -> [String?] { parent + own }
    }
}
