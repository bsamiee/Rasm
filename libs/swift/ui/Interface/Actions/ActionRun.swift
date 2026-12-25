internal import AsyncAlgorithms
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
    private enum Phase {
        case idle
        case running
        case succeeded
        case failed(any Error)
    }

    public private(set) var progress: ProgressManager?
    public private(set) var failures = 0
    private var phase: Phase = .idle
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var launch: (owner: ObjectIdentifier, action: @MainActor () -> Bool)?

    public init() {}

    public var execution: ExecutionState<any Error> {
        switch phase {
        case .idle: .idle
        case .running: .running(progress: progress?.determinateFraction)
        case .succeeded: .succeeded
        case .failed(let failure): .failed(failure)
        }
    }

    public var isRunning: Bool {
        switch phase {
        case .running: true
        case .idle, .succeeded, .failed: false
        }
    }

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
    ) -> Bool {
        switch (isRunning, policy) {
        case (true, .ignoreWhileRunning), (true, .cancelWhileRunning): return false
        case (false, _), (true, .restartLatest):
            let started = ProgressManager(totalCount: nil)
            (progress, phase) = (started, .running)
            task.take()?.cancel()
            let next = Task.immediate { @MainActor in
                let outcome = await Result { () async throws(Failure) in try await action(started) }
                settle(outcome, for: started, onCompletion: onCompletion)
            }
            let superseded = isCurrent(started) ? exchange(&task, with: next) : next
            superseded?.cancel()
            return true
        }
    }

    @discardableResult public func cancel() -> Bool { task?.cancel() != nil }

    private func isCurrent(_ started: ProgressManager) -> Bool { isRunning && progress === started }

    private func settle<Failure: Error>(_ outcome: Result<Void, Failure>, for finished: ProgressManager, onCompletion: @MainActor (Result<Void, Failure>?) -> Void) {
        switch (isCurrent(finished), outcome, Task.isCancelled) {
        case (false, _, _): break
        case (true, _, true), (true, .failure(is CancellationError), false):
            (phase, task) = (.idle, nil)
            onCompletion(nil)
        case (true, .success, false):
            (phase, task) = (.succeeded, nil)
            onCompletion(outcome)
        case (true, .failure(let failure), false):
            (phase, task, failures) = (.failed(failure), nil, failures + 1)
            onCompletion(outcome)
        }
    }

    // --- [OWNERSHIP]

    func attach(_ owner: ObjectIdentifier, action: @escaping @MainActor () -> Bool) { launch = (owner, action) }

    func detach(_ owner: ObjectIdentifier) { launch = launch?.owner == owner ? nil : launch }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ProgressManager {
    public var determinateFraction: Double? { isIndeterminate || !fractionCompleted.isFinite ? nil : min(1, max(0, fractionCompleted)) }

    public var latestStatusMessage: String? { summary(of: \.statusMessage).compactMap(\.self).last }

    public func advance(over estimate: Duration, through fraction: Double = 0.85, clock: some Clock<Duration> = SuspendingClock()) async {
        setCounts { completed, total in (completed, total) = (0, 100) }
        await AsyncTimerSequence(interval: estimate / 100, clock: clock).prefix(Int((min(1, max(0, fraction)) * 100).rounded())).forEach { _ in complete(count: 1) }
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
