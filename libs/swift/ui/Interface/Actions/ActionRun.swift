private import Algorithms
internal import AsyncAlgorithms
private import CasePathsCore
internal import Concurrency
public import Foundation
public import Observation

// --- [TYPES] ---------------------------------------------------------------------------

public enum ActionConcurrencyPolicy: Hashable, CaseIterable, Sendable {
    case ignoreWhileRunning
    case restartLatest
    case cancelWhileRunning
}

@MainActor @Observable public final class ActionRun {
    public private(set) var progress: ProgressManager?
    public private(set) var failures = 0
    private var phase: ExecutionState<any Error> = .idle
    @ObservationIgnored private var active: (owner: ObjectIdentifier?, task: Task<Void, Never>?)?
    @ObservationIgnored private var launch: (owner: ObjectIdentifier, action: @MainActor () -> Bool)?

    public init() {}

    public var execution: ExecutionState<any Error> { isRunning ? .running(progress: progress?.determinateFraction) : phase }

    public var isRunning: Bool { phase.is(\.running) }

    public var statusMessage: String? {
        switch phase {
        case .running: progress?.latestStatusMessage
        case .failed(let failure): failure.localizedDescription
        case .idle, .succeeded: nil
        }
    }

    // --- [EXECUTION]

    @discardableResult public func start() -> Bool { launch?.action() ?? false }

    @discardableResult public func start<Failure: Error>(
        _ policy: ActionConcurrencyPolicy = .ignoreWhileRunning, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void,
        onCompletion: @escaping @MainActor (Result<Void, Failure>?) -> Void
    ) -> Bool { start(policy, owner: nil, action: action, onCompletion: onCompletion) }

    func start<Failure: Error>(
        _ policy: ActionConcurrencyPolicy, owner: ObjectIdentifier?, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Void,
        onCompletion: @escaping @MainActor (Result<Void, Failure>?) -> Void
    ) -> Bool {
        switch (isRunning, policy) {
        case (true, .ignoreWhileRunning), (true, .cancelWhileRunning): return false
        case (false, _), (true, .restartLatest):
            let started = ProgressManager(totalCount: nil)
            let previous = exchange(&active, with: (owner, nil))
            (progress, phase) = (started, .running())
            previous?.task?.cancel()
            let next = Task.immediate { @MainActor in
                let outcome = await Result { () async throws(Failure) in try await action(started) }
                settle(outcome, for: started, onCompletion: onCompletion)
            }
            switch active {
            case .some where isCurrent(started): active?.task = next
            default: next.cancel()
            }
            return true
        }
    }

    @discardableResult public func cancel() -> Bool {
        let running = active.take()
        running?.task?.cancel()
        return running != nil
    }

    private func isCurrent(_ started: ProgressManager) -> Bool { isRunning && progress === started }

    private func settle<Failure: Error>(_ outcome: Result<Void, Failure>, for finished: ProgressManager, onCompletion: @MainActor (Result<Void, Failure>?) -> Void) {
        let completion = Task.isCancelled || active == nil ? nil : outcome
        switch completion {
        case _ where !isCurrent(finished): break
        case nil, .failure(is CancellationError)?:
            (phase, active) = (.idle, nil)
            onCompletion(nil)
        case .success?:
            (phase, active) = (.succeeded, nil)
            onCompletion(outcome)
        case .failure(let failure)?:
            (phase, active, failures) = (.failed(failure), nil, failures + 1)
            onCompletion(outcome)
        }
    }

    // --- [OWNERSHIP]

    func attach(_ owner: ObjectIdentifier, action: @escaping @MainActor () -> Bool) { launch = (owner, action) }

    func detach(_ owner: ObjectIdentifier, cancelling: Bool = false) {
        launch = launch?.owner == owner ? nil : launch
        switch active?.owner {
        case owner where cancelling: cancel()
        case owner: active?.owner = nil
        default: break
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProgressManager {
    public var determinateFraction: Double? { isIndeterminate || !fractionCompleted.isFinite ? nil : min(1, max(0, fractionCompleted)) }

    public var latestStatusMessage: String? { summary(of: \.statusMessage).reversed().firstNonNil(\.self) }

    public func advance(over estimate: Duration, through fraction: Double = 0.85, steps: Int = 100, clock: some Clock<Duration> = SuspendingClock()) async {
        let units = max(1, steps)
        let stop = Int(exactly: (min(1, max(0, fraction)) * Double(units)).rounded()) ?? units
        setCounts { completed, total in (completed, total) = (0, units) }
        await AsyncTimerSequence(interval: estimate / units, clock: clock).prefix(stop).forEach { _ in complete(count: 1) }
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
