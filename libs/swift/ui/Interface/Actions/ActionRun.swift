private import Algorithms
internal import AsyncAlgorithms
private import CasePaths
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
    @MainActor fileprivate final class Attempt {
        @CasePathable fileprivate enum Stage {
            case launching
            case running(Task<Void, Never>)
            case stopping
        }

        let progress = ProgressManager(totalCount: nil)
        var completion: (@MainActor () -> Void)?
        private let owner: ObjectIdentifier?
        private var stage = Stage.launching

        init(_ owner: ObjectIdentifier?) { self.owner = owner }

        private var isStopping: Bool { stage.is(\.stopping) }

        func perform<Output: Sendable, Failure: Error>(_ action: @MainActor (ProgressManager) async throws(Failure) -> Output) async -> Result<Output, Failure>? {
            let outcome: Result<Output, Failure>? = !isStopping ? await Result { () async throws(Failure) in try await action(self.progress) } : nil
            return switch outcome {
            case .failure(let error)? where error.isCancellation: nil
            case .success? where isStopping: nil
            case .success?, .failure?, nil: outcome
            }
        }

        func follow(_ launched: Task<Void, Never>) {
            switch stage {
            case .launching: stage = .running(launched)
            case .running, .stopping: launched.cancel()
            }
        }

        @discardableResult func stop() -> Bool {
            switch exchange(&stage, with: .stopping) {
            case .launching: return true
            case .running(let task):
                task.cancel()
                return true
            case .stopping: return false
            }
        }

        @discardableResult func stop(where isOwner: (ObjectIdentifier) -> Bool) -> Bool { owner.map(isOwner) == true && stop() }

        func supersede() {
            completion = nil
            stop()
        }
    }

    public private(set) var progress: ProgressManager?
    public private(set) var failures = 0
    private var attempt: Attempt?
    private var ending: ExecutionState<any Error> = .idle

    @ObservationIgnored private var launches: OrderedDictionary<ObjectIdentifier, @MainActor () -> Bool> = [:]

    public init() {}

    isolated deinit { attempt?.stop { _ in true } }

    public var execution: ExecutionState<any Error> { attempt.map { .running(progress: $0.progress.determinateFraction) } ?? ending }
    public var isRunning: Bool { attempt != nil }
    public var statusMessage: String? { attempt.map { $0.progress.latestStatusMessage } ?? ending[case: \.failed]?.localizedDescription }

    // --- [EXECUTION]

    @discardableResult public func start() -> Bool { launches.values.last?() ?? false }

    @discardableResult public func start<Output: Sendable, Failure: Error>(
        _ policy: ActionConcurrencyPolicy = .ignoreWhileRunning, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Output,
        onSuccess: @escaping @MainActor (Output) -> Void = { _ in }, onFailure: @escaping @MainActor (Failure) -> Void = { _ in }, onCancel: @escaping @MainActor () -> Void = {}
    ) -> Bool { start(policy, owner: nil, action: action, onSuccess: onSuccess, onFailure: onFailure, onCancel: onCancel) }

    func start<Output: Sendable, Failure: Error>(
        _ policy: ActionConcurrencyPolicy, owner: ObjectIdentifier?, action: @escaping @MainActor (ProgressManager) async throws(Failure) -> Output, onSuccess: @escaping @MainActor (Output) -> Void,
        onFailure: @escaping @MainActor (Failure) -> Void, onCancel: @escaping @MainActor () -> Void
    ) -> Bool {
        switch (attempt, policy) {
        case (_?, .ignoreWhileRunning): return false
        case (_?, .cancelWhileRunning):
            cancel()
            return false
        case (nil, _), (_?, .restartLatest):
            let next = Attempt(owner)
            var answer: Result<Output, Failure>?
            next.completion = { [weak self] in
                self?.settle(answer)
                switch answer {
                case .success(let output)?: onSuccess(output)
                case .failure(let error)?: onFailure(error)
                case nil: onCancel()
                }
            }
            let replaced = exchange(&attempt, with: next)
            progress = next.progress
            replaced?.supersede()
            next.follow(
                Task.immediate { @MainActor in
                    answer = await next.perform(action)
                    next.completion.take()?()
                })
            return true
        }
    }

    @discardableResult public func cancel() -> Bool { attempt?.stop() ?? false }

    public func settled() async { _ = await Observations { self.isRunning }.contains(false) }

    private func settle<Output: Sendable, Failure: Error>(_ outcome: Result<Output, Failure>?) {
        attempt = nil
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
        attempt?.stop { $0 == owner }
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

extension BinaryFloatingPoint { var unitFraction: Self? { isFinite ? Swift.min(1, Swift.max(0, self)) : nil } }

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
