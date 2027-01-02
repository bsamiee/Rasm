internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
public import Encoding
internal import Files
public import Foundation
public import Host
internal import OrderedCollections
public import Processes
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ApplicationSession {
    public struct PerformedAction: Encodable, Sendable {
        public struct Diagnosis: Encodable, Sendable {
            public let usage: EncodedResult<ResourceUsage.Interval>
            public let powerAssertions: EncodedResult<[SystemSleep.Assertion.Kind: [String]]>
            public let load: EncodedResult<SystemLoad.Interval>
            public let faults: EncodedResult<[LogEntry]>
        }

        public struct PasteboardChange: Encodable, Sendable {
            public enum Attribution: String, Encodable, Sendable { case unknown }

            public let before: Int
            public let after: Int
            public let attribution: Attribution
        }

        private enum CodingKeys: CodingKey {
            case outcomes
            case state
            case diagnosis
            case written
            case pasteboard
            case pasteboardChange
            case frames
            case released
        }

        public internal(set) var outcomes: [Result<ActionStep.StepOutcome, AutomationError>]
        public internal(set) var state: InstanceState
        public let diagnosis: Diagnosis?
        public internal(set) var written: Result<[URL], AutomationError>?
        public internal(set) var pasteboard: Result<Pasteboard, AutomationError>?
        public internal(set) var pasteboardChange: PasteboardChange?
        public internal(set) var frames: Result<[Recording.KeyFrame], AutomationError>?
        public internal(set) var released: [AutomationError]

        public func encode(to encoder: any Encoder) throws(any Error) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(outcomes.map(EncodedResult.init), forKey: .outcomes)
            try fields.encode(state, forKey: .state)
            try fields.encodeIfPresent(diagnosis, forKey: .diagnosis)
            try fields.encodeIfPresent(written, forKey: .written)
            try fields.encodeIfPresent(pasteboard, forKey: .pasteboard)
            try fields.encodeIfPresent(pasteboardChange, forKey: .pasteboardChange)
            try fields.encodeIfPresent(frames, forKey: .frames)
            try fields.encode(released, forKey: .released)
        }
    }

    struct BatchEntry: Sendable {
        let outcome: Result<ActionStep.StepOutcome, AutomationError>
        var opened: [CGWindowID] = []
        var interrupted = false

        static func perform(
            _ steps: [ActionStep], batch: ActionPolicy.Batch, stepping: (Int) -> Void, attempting attempt: (Int, ActionStep) async -> Self, closed: () async -> Bool,
            draining drain: () -> [AutomationError], listing popUps: () throws(AutomationError) -> [CGWindowID]
        ) async -> (outcomes: [Result<ActionStep.StepOutcome, AutomationError>], released: [AutomationError]) {
            var entries: [Self] = []
            func advance(from index: Int) async -> Int? {
                switch index {
                case steps.endIndex...: return nil
                default:
                    stepping(index)
                    let entry = await attempt(index, steps[index])
                    entries.append(entry)
                    return await closed() || entry.stops(batch) ? index : await advance(from: index + 1)
                }
            }
            let stopped = await advance(from: steps.startIndex)
            let released = withTaskCancellationShield { drain() }
            let standing = Result { () throws(AutomationError) in try entries.contains { !$0.opened.isEmpty } ? Set(popUps()) : [] }
            let blocker = stopped ?? entries.count
            let outcomes = steps.indices.map { index -> Result<ActionStep.StepOutcome, AutomationError> in
                switch index {
                case entries.indices:
                    let entry = entries[index]
                    return entry.opened.isEmpty
                        ? entry.outcome
                        : entry.outcome.map { delivery in
                            delivery.with { updated in
                                updated.popUps = entry.opened.map { number in .init(window: number, closed: standing.success?.contains(number) == false) }
                                updated.observationFailure = AutomationError([updated.observationFailure, standing.failure])
                            }
                        }
                case blocker: return .failure(.cancelled)
                default: return .success(.init(proof: .skipped, blockedBy: blocker))
                }
            }
            return (outcomes, released)
        }

        static func run(
            exits: some AsyncSequence<Void, Never> & Sendable, stops: some AsyncSequence<Void, Never> & Sendable, hasExited: @escaping @Sendable () -> Bool,
            executing execute: @escaping @Sendable () async -> Self
        ) async -> Self {
            await withTaskGroup(of: Result<Self, AutomationError>?.self) { group in
                group.addImmediateTask { await exits.first { _ in true }.map { _ in .failure(.system(.noSuchProcess)) } }
                group.addImmediateTask {
                    _ = await stops.first { _ in true }
                    return Task.isCancelled ? nil : .failure(hasExited() ? .system(.noSuchProcess) : .cancelled)
                }
                _ = group.addTaskUnlessCancelled { .success(await execute()) }
                let first = await group.compactMap(\.self).first { _ in true }
                group.cancelAll()
                switch first {
                case .success(let entry)?: return entry
                case .failure(let reason)?:
                    let finished = await group.compactMap { $0?.success }.first { _ in true }
                    return (finished ?? Self(outcome: .failure(reason))).ended(by: reason)
                case nil: return Self(outcome: .failure(.cancelled), interrupted: true)
                }
            }
        }

        private func stops(_ batch: ActionPolicy.Batch) -> Bool {
            switch outcome {
            case _ where interrupted: true
            case .failure(let failure): batch == .sequential || failure.endsBatch
            case .success(let evidence):
                evidence.proof == .exit || batch == .sequential && evidence.isUnanswered || evidence.observationFailure?.endsBatch == true || evidence.restored?.endsBatch == true
                    || evidence.tried.contains(where: \.failure.endsBatch)
            }
        }

        private func ended(by reason: AutomationError) -> Self {
            let ended: Result<ActionStep.StepOutcome, AutomationError> =
                switch (reason, outcome) {
                case (.system(.noSuchProcess), .success(let outcome)):
                    .success(
                        outcome.with { observed in
                            observed.proof = .exit
                            observed.observationFailure = reason.adding([observed.observationFailure])
                        })
                case (.system(.noSuchProcess), .failure(let failure)) where failure != .cancelled: .success(ActionStep.StepOutcome(proof: .exit, observationFailure: reason.adding([failure])))
                case (.cancelled, .success(let outcome)) where interrupted: .success(outcome.with { $0.observationFailure = AutomationError([$0.observationFailure, reason]) })
                case (.cancelled, .success): outcome
                case (.cancelled, .failure(let failure)) where failure != .cancelled: outcome
                case (_, _): .failure(reason)
                }
            return Self(outcome: ended, opened: opened, interrupted: true)
        }
    }

    private struct Baseline: Sendable {
        private let process: ProcessInstance
        private let at = Date.now
        private let usage: Result<ResourceUsage, Errno>
        private let load = Result { () throws(HostError) in try SystemLoad() }

        init(of process: ProcessInstance) { (self.process, usage) = (process, Result { () throws(Errno) in try ResourceUsage(of: process) }) }

        func diagnosis() async -> PerformedAction.Diagnosis {
            PerformedAction.Diagnosis(
                usage: EncodedResult(usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                powerAssertions: EncodedResult(Result { () throws(HostError) in try SystemSleep.assertions(of: process) }),
                load: EncodedResult(load.flatMap { start in Result { () throws(HostError) in try SystemLoad.Interval(since: start) } }),
                faults: EncodedResult(
                    await Result { () async throws(ProcessError) in try await LogEntry.history(of: .process(process), since: at, limit: .max, matching: .matching(levels: [.fault])) }))
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public nonisolated func perform(
        _ steps: [ActionStep], record options: Recording.Options? = nil, policy: ActionPolicy = ActionPolicy(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(AutomationError) -> PerformedAction {
        try await requireOpen()
        let timing = policy.inputTiming
        let counts = [policy.stepLimit, policy.rowSearchBudget, policy.menuDepth, policy.hostDepth, timing.dragStepRange.lowerBound, timing.clicksPerInterval]
        let tolerance = policy.frameWrite.tolerance
        let distances: [Double] = [policy.windowFrameTolerance, policy.resizeMargin, timing.dragStepPoints, tolerance.origin.x, tolerance.origin.y, tolerance.size.width, tolerance.size.height]
        let intervals = [timing.replyLimit, timing.maximumCadence, timing.textStrokeSpacing, timing.settle]
        try counts.first { $0 < 0 }.map { AutomationError.invalidValue(.number(Double($0))) }?.raise()
        try distances.first { !$0.isFinite || $0 < 0 }.map { AutomationError.invalidValue(.number($0)) }?.raise()
        try intervals.first { $0 < .zero }.map { AutomationError.invalidValue(.number($0 / .seconds(1))) }?.raise()
        try AutomationError.require(policy.through != .source, .invalidValue(.text(InputRoute.Kind.source.rawValue)))
        return try await acting.withLock { [self] () async throws(AutomationError) -> PerformedAction in
            try await requireOpen()
            let (observations, foreground) = (policy.observations, policy.foreground)
            let readsPasteboard = !observations.isDisjoint(with: [.pasteboard, .pasteboardText])
            let before = readsPasteboard ? NSPasteboard.general.changeCount : nil
            let previous = try foreground != nil ? RunningApplication.front.flatMap { front in front.process == instance.process ? nil : front } : nil
            let work = { [self] () async throws(AutomationError) in
                let run = { [self] () async throws(AutomationError) -> PerformedAction in
                    let (executed, frames, restoration): (Result<PerformedAction, AutomationError>, Result<[Recording.KeyFrame], AutomationError>?, AutomationError?) =
                        switch options {
                        case let options?: await record(options, unrecorded: .run) { [self] began async throws(AutomationError) in try await act(steps, policy: policy, clock: clock, stepping: began) }
                        case nil: (await Result { () async throws(AutomationError) in try await act(steps, policy: policy, clock: clock) }, nil, nil)
                        }
                    let opened = executed.success?.outcomes.contains { $0.success?.openedContainer != nil } == true
                    let restored: Result<ActivationState?, AutomationError> =
                        switch previous {
                        case let previous? where !opened: await hasTransientSurface ? .success(nil) : await returnFront(to: previous, clock: clock)
                        case .some, nil: .success(nil)
                        }
                    let failure = AutomationError([restoration, restored.failure])
                    let state = restored.success.flatMap(\.self) == nil ? nil : await update(reconciling: false)
                    var report = try executed.mapError { $0.adding([failure]) }.get()
                    report.state = state ?? report.state
                    report.frames = frames
                    report.released += [failure].compactMap(\.self)
                    report.outcomes =
                        restored == .success(.restored(back: true))
                        ? report.outcomes.map { entry in entry.map { outcome in outcome.with { $0.restored = $0.restored?.returningFront } } } : report.outcomes
                    return report
                }
                return try await foreground != nil ? foregroundPermit.holding(excluding: instance.matches, run) : (value: Result(catching: run), released: AutomationError?.none)
            }
            let observed = try await observations.contains(.files) ? FileEvent.written(await documentFiles, during: work) : nil
            let hold =
                switch observed {
                case let observed?: observed.value
                case nil: try await work()
                }
            var report = try hold.value.mapError { $0.adding([hold.released]) }.get()
            report.released += [hold.released].compactMap(\.self)
            report.written = observed?.written.mapError(AutomationError.file)
            report.pasteboardChange = before.flatMap { baseline in
                let after = NSPasteboard.general.changeCount
                return baseline == after ? nil : PerformedAction.PasteboardChange(before: baseline, after: after, attribution: .unknown)
            }
            report.pasteboard =
                switch report.pasteboardChange {
                case let change?:
                    await Result { () async throws(AutomationError) in
                        let snapshot = try await Pasteboard(reading: observations.contains(.pasteboardText), policy: self.policy.pasteboard)
                        try AutomationError.require(snapshot.changeCount == change.after, .readBack(.number(Double(snapshot.changeCount))))
                        return snapshot
                    }
                case nil: nil
                }
            return report
        }
    }

    @concurrent private nonisolated func act(
        _ steps: [ActionStep], policy: ActionPolicy, clock: some Clock<Duration>, stepping: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws(AutomationError) -> PerformedAction {
        try await step { [self] in
            let process = instance.process
            let baseline = policy.observations.contains(.diagnostics) ? Baseline(of: process) : nil
            let environment = ActionStep.InputEnvironment(policy: policy, clock: clock)
            let clipboard = await pasteboardReference.map(ElementReference.control)
            let (outcomes, released) = await BatchEntry.perform(steps, batch: policy.batch, stepping: stepping) { [self] _, step in
                await run(step, clipboard: clipboard, environment: environment)
            } closed: { [self] in
                await closed
            } draining: {
                environment.drain()
            } listing: { () throws(AutomationError) in
                try AutomationError.catching { try connection.windows(reading: []) }.popUps(of: process.pid)
            }
            let state = await update(reconciling: false)
            let stalled = (state.running?.status ?? .responding) != .responding
            let missed = outcomes.contains { $0.success?.isUnanswered != false }
            let diagnosis = stalled || missed ? await baseline?.diagnosis() : nil
            return PerformedAction(outcomes: outcomes, state: state, diagnosis: diagnosis, released: released)
        }
    }

    private nonisolated func run(_ step: ActionStep, clipboard: ElementReference?, environment: ActionStep.InputEnvironment<some Clock<Duration>>) async -> BatchEntry {
        let exits = channels.live.stream().compactMap { message in message.event?.change.exited.map { _ in () } }
        return await BatchEntry.run(
            exits: exits, stops: channels.stopping.stream(), hasExited: { [instance] in instance.process.hasExited },
            executing: { [self] in
                let run = await Result { () async throws(AutomationError) in try await perform(step, clipboard: clipboard, environment: environment) }
                return BatchEntry(outcome: run.flatMap(\.outcome), opened: run.success?.opened ?? [], interrupted: Task.isCancelled)
            })
    }

    private nonisolated func perform(
        _ step: ActionStep, clipboard: ElementReference?, environment: ActionStep.InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> (outcome: Result<ActionStep.StepOutcome, AutomationError>, opened: [CGWindowID]) {
        try await requireOpen()
        let process = instance.process.pid
        let isConsented = environment.policy.foreground != nil
        let previous = try isConsented ? nil : RunningApplication.front
        let before = try InteractionSnapshot(on: connection, reading: .all, front: previous?.process.pid)
        let ran = await Result { () async throws(AutomationError) in try await ActionStep.Execution(step, on: self, among: before.windows, environment: environment).run(clipboard: clipboard) }
        let after = Result { () throws(AutomationError) in try InteractionSnapshot(on: connection) }
        let listed = after.map(\.windows).flatMapError { _ in Result { () throws(AutomationError) in try AutomationError.catching { try connection.windows(reading: []) } } }
        let performed = ran.success
        let consented: Set<ActionStep.StepOutcome.Disturbance.Invariant> = isConsented ? .foreground : []
        let opening: Set<ActionStep.StepOutcome.Disturbance.Invariant> = performed?.openedContainer == nil ? [] : .opening
        let isSettled = performed?.activation == nil && performed?.openedContainer == nil && listed.success?.transients(of: process).isSubset(of: before.windows.transients(of: process)) == true
        let returned: Result<ActivationState?, AutomationError> =
            switch previous {
            case let previous? where isSettled && previous.process != instance.process: await returnFront(to: previous, clock: environment.clock)
            case .some, nil: .success(nil)
            }
        let current = returned == .success(nil) ? after : Result { () throws(AutomationError) in try InteractionSnapshot(on: connection) }
        let repaired = await withTaskCancellationShield {
            switch after {
            case .success(let after):
                await before.repairDisturbances(
                    after: after, current: current, by: process, posting: performed?.route?.destination.number, permitting: consented.union(opening), on: connection,
                    within: environment.policy.inputTiming.settle, clock: environment.clock)
            case .failure(let failure): (disturbances: [ActionStep.StepOutcome.Disturbance](), failure: Optional(failure))
            }
        }
        let failures = [returned.failure, repaired.failure, listed.failure]
        let outcome = ran.mapError { $0.adding(failures) }.map { outcome in
            outcome.with { evidence in
                evidence.activation = returned.success.flatMap(\.self) ?? evidence.activation
                evidence.restored = AutomationError([evidence.restored] + failures)
                evidence.disturbed = repaired.disturbances
            }
        }
        let shown = OrderedSet(listed.success?.popUps(of: process) ?? [])
        return (outcome, shown.subtracting(before.windows.popUps(of: process)).elements)
    }
}

extension AutomationError {
    var endsBatch: Bool { errors.contains { error in error == .cancelled || error == .system(.noSuchProcess) || error[case: \.undelivered]?.contains(where: \.failure.endsBatch) == true } }

    fileprivate var returningFront: Self? { Self(errors.filter { failure in !failure.is(\.frontKept) }) }
}
