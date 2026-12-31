internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
public import Encoding
internal import Files
public import Foundation
public import Host
internal import IdentifiedCollections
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

        public let outcomes: [Result<ActionStep.StepOutcome, AutomationError>]
        public let state: InstanceState
        public let diagnosis: Diagnosis?
        public let written: Result<[URL], AutomationError>?
        public let pasteboard: Result<Pasteboard, AutomationError>?
        public let pasteboardChange: PasteboardChange?
        public let frames: Result<[Recording.KeyFrame], AutomationError>?
        public let released: [AutomationError]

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
        private enum StepRun: Sendable {
            case finished(BatchEntry)
            case interrupted(AutomationError)
        }

        private struct Progress {
            private(set) var entries: [BatchEntry] = []
            private(set) var isBlocked = false

            mutating func run(_ steps: [ActionStep], batch: ActionPolicy.Batch, stepping: (Int) -> Void, attempting attempt: (Int, ActionStep) async -> BatchEntry, closed: () async -> Bool) async {
                while !isBlocked, !Task.isCancelled, entries.count < steps.count {
                    let index = entries.count
                    stepping(index)
                    let entry = await attempt(index, steps[index])
                    let isClosed = await closed()
                    entries.append(entry)
                    isBlocked = entry.stops(batch) || isClosed
                }
            }
        }

        let outcome: Result<ActionStep.StepOutcome, AutomationError>
        var opened: [CGWindowID] = []
        var interrupted = false

        static func perform(
            _ steps: [ActionStep], batch: ActionPolicy.Batch, stepping: (Int) -> Void, attempting attempt: (Int, ActionStep) async -> Self, closed: () async -> Bool,
            draining drain: () -> [AutomationError], listing popUps: () throws(AutomationError) -> [CGWindowID]
        ) async -> (outcomes: [Result<ActionStep.StepOutcome, AutomationError>], released: [AutomationError]) {
            var progress = Progress()
            await progress.run(steps, batch: batch, stepping: stepping, attempting: attempt, closed: closed)
            let (entries, isBlocked) = (progress.entries, progress.isBlocked)
            let blocker = isBlocked ? entries.count - 1 : entries.count
            let refused = isBlocked || entries.count == steps.count ? [] : [Self(outcome: .failure(.cancelled), interrupted: true)]
            let skipped = steps.dropFirst(entries.count + refused.count).map { _ in Self(outcome: .success(ActionStep.StepOutcome(proof: .skipped, blockedBy: blocker))) }
            let released = drain()
            let standing = Result { () throws(AutomationError) in try entries.contains { !$0.opened.isEmpty } ? Set(popUps()) : [] }
            let outcomes = (entries + refused + skipped).map { entry in
                entry.outcome.map { delivery in
                    delivery.with { updated in
                        updated.popUps = entry.opened.map { number in .init(window: number, closed: standing.map { !$0.contains(number) } == .success(true)) }
                        updated.observationFailure = AutomationError([updated.observationFailure, entry.opened.isEmpty ? nil : standing.failure])
                    }
                }
            }
            return (outcomes, released)
        }

        static func run(
            exits: some AsyncSequence<Void, Never> & Sendable, stops: some AsyncSequence<Void, Never> & Sendable, hasExited: @escaping @Sendable () -> Bool,
            executing execute: @escaping @Sendable () async -> Self
        ) async -> Self {
            await withTaskGroup(of: StepRun?.self) { group in
                group.addTask { .finished(await execute()) }
                group.addTask { await exits.first { _ in true }.map { _ in .interrupted(.system(.noSuchProcess)) } }
                group.addTask {
                    _ = await stops.first { _ in true }
                    return Task.isCancelled ? nil : .interrupted(hasExited() ? .system(.noSuchProcess) : .cancelled)
                }
                let first = await group.compactMap(\.self).first { _ in true }
                group.cancelAll()
                switch first {
                case .finished(let entry)?: return entry
                case .interrupted(let reason)?:
                    let finished = await group.compactMap { run in
                        switch run {
                        case .finished(let entry)?: entry
                        case .interrupted?, nil: nil
                        }
                    }.first { _ in true }
                    return (finished ?? Self(outcome: .failure(reason))).ended(by: reason)
                case nil: return Self(outcome: .failure(.cancelled), interrupted: true)
                }
            }
        }

        fileprivate func stops(_ batch: ActionPolicy.Batch) -> Bool {
            switch (outcome, batch) {
            case _ where interrupted: true
            case (.failure(let failure), _) where failure.errors.first == .system(.noSuchProcess) || failure.errors.first == .cancelled: true
            case (.success(let evidence), _) where evidence.proof == .exit: true
            case (.failure, .sequential): true
            case (.success(let evidence), .sequential): evidence.isUnanswered
            case (_, .independent): false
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
                default: .failure(reason)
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

    private struct BatchReport: Editable, Sendable {
        var outcomes: [Result<ActionStep.StepOutcome, AutomationError>]
        var state: InstanceState
        let diagnosis: PerformedAction.Diagnosis?
        let released: [AutomationError]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    public nonisolated func perform(
        _ steps: [ActionStep], record options: Recording.Options? = nil, policy: ActionPolicy = ActionPolicy(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(AutomationError) -> PerformedAction {
        try await requireOpen()
        let limits: [Double] = [
            Double(policy.stepLimit), Double(policy.rowSearchBudget), Double(policy.menuDepth), Double(policy.hostDepth), Double(policy.landingTolerance), Double(policy.frameTolerance),
            Double(policy.resizeMargin)
        ]
        try limits.first { value in !value.isFinite || value < 0 }.map { value in AutomationError.invalidValue(.number(value)) }?.raise()
        try AutomationError.require(policy.through != .source, .invalidValue(.text(InputRoute.Kind.source.rawValue)))
        return try await acting.withLock { [self] () async throws(AutomationError) -> PerformedAction in
            try await requireOpen()
            let observations = policy.observations
            let readsPasteboard = !observations.isDisjoint(with: [.pasteboard, .pasteboardText])
            let before = readsPasteboard ? NSPasteboard.general.changeCount : nil
            let previous = try observations.contains(.foreground) ? RunningApplication.front.flatMap { front in front.process == instance.process ? nil : front } : nil
            let work = { () async throws(AutomationError) in
                let run = { () async -> (Result<BatchReport, AutomationError>, Result<[Recording.KeyFrame], AutomationError>?, AutomationError?) in
                    let executed: (Result<BatchReport, AutomationError>, Result<[Recording.KeyFrame], AutomationError>?, AutomationError?) =
                        switch options {
                        case let options?:
                            await self.record(options, unrecorded: .run) { began async throws(AutomationError) in try await self.act(steps, policy: policy, clock: clock, stepping: began) }
                        case nil: (await Result { () async throws(AutomationError) in try await self.act(steps, policy: policy, clock: clock) }, nil, nil)
                        }
                    let opened = executed.0.success?.outcomes.contains { outcome in outcome.success?.openedContainer != nil } == true
                    let isStanding = await self.hasTransientSurface || opened
                    let restored = await self.returnFront(to: isStanding ? nil : previous, clock: clock)
                    let isReturned = restored == .success(.restored(back: true))
                    let state = restored.success.flatMap(\.self) == nil ? nil : await self.update(reconciling: false)
                    let refreshed = executed.0.map { report in
                        report.with { updated in
                            updated.state = state ?? updated.state
                            updated.outcomes = isReturned ? updated.outcomes.map { entry in entry.map { outcome in outcome.with { $0.restored = $0.restored?.returningFront } } } : updated.outcomes
                        }
                    }
                    return (refreshed, executed.1, AutomationError([executed.2, restored.failure]))
                }
                return try await observations.contains(.foreground)
                    ? self.foregroundGrant.holding(excluding: self.instance.matches, run) : (value: Result<_, Never>.success(run()), released: AutomationError?.none)
            }
            let observed = try await observations.contains(.files) ? FileEvent.written(await documentFiles, during: work) : nil
            let hold =
                switch observed {
                case let observed?: observed.value
                case nil: try await work()
                }
            let written = observed.map { monitored in monitored.written.mapError { error in AutomationError.file(error) } }
            let (outcome, frames, unrestored) = hold.value.get()
            let acted = try outcome.get()
            let change = before.flatMap { baseline in
                let after = NSPasteboard.general.changeCount
                return baseline == after ? nil : PerformedAction.PasteboardChange(before: baseline, after: after, attribution: .unknown)
            }
            let snapshot: Result<Pasteboard, AutomationError>? =
                switch change {
                case let change?:
                    await Result { () async throws(AutomationError) in
                        let snapshot = try await Pasteboard(reading: observations.contains(.pasteboardText))
                        try AutomationError.require(snapshot.changeCount == change.after, .readBack(.number(Double(snapshot.changeCount))))
                        return snapshot
                    }
                case nil: nil
                }
            return PerformedAction(
                outcomes: acted.outcomes, state: acted.state, diagnosis: acted.diagnosis, written: written, pasteboard: snapshot, pasteboardChange: change, frames: frames,
                released: acted.released + [unrestored, hold.released].compactMap(\.self))
        }
    }

    @concurrent private nonisolated func act(
        _ steps: [ActionStep], policy: ActionPolicy, clock: some Clock<Duration>, stepping: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws(AutomationError) -> BatchReport {
        try await self.step { [self] in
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
            return BatchReport(outcomes: outcomes, state: state, diagnosis: diagnosis, released: released)
        }
    }

    private nonisolated func run(_ step: ActionStep, clipboard: ElementReference?, environment: ActionStep.InputEnvironment<some Clock<Duration>>) async -> BatchEntry {
        let exits = channels.live.stream().compactMap { message in message.event?.change.exited.map { _ in () } }
        return await BatchEntry.run(
            exits: exits, stops: channels.stopping.stream(), hasExited: { [instance] in instance.process.hasExited },
            executing: { [self] in
                let run = await Result { () async throws(AutomationError) in try await perform(step, clipboard: clipboard, environment: environment) }
                let isInterrupted = Task.isCancelled
                return switch run {
                case .success(let (outcome, opened)): BatchEntry(outcome: outcome, opened: opened, interrupted: isInterrupted)
                case .failure(let failure): BatchEntry(outcome: .failure(failure), interrupted: isInterrupted)
                }
            })
    }

    private nonisolated func perform(
        _ step: ActionStep, clipboard: ElementReference?, environment: ActionStep.InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> (outcome: Result<ActionStep.StepOutcome, AutomationError>, opened: [CGWindowID]) {
        try await requireOpen()
        let process = instance.process.pid
        let previous = try RunningApplication.front.flatMap { front in front.process == instance.process ? nil : front }
        let before = try InteractionSnapshot(on: connection, reading: .all)
        let ran = await Result { () async throws(AutomationError) in try await ActionStep.Execution(step, on: self, among: before.windows, environment: environment).run(clipboard: clipboard) }
        let after = Result { () throws(AutomationError) in try InteractionSnapshot(on: connection) }
        let listed = after.map(\.windows).flatMapError { _ in Result { () throws(AutomationError) in try AutomationError.catching { try connection.windows(reading: []) } } }
        let isSurfaced = listed.map { windows in !windows.transients(of: process).isSubset(of: before.windows.transients(of: process)) }
        let performed = ran.success
        let consented: Set<ActionStep.StepOutcome.Disturbance.Invariant> = environment.policy.foreground == nil ? [] : .foreground
        let presented: Set<ActionStep.StepOutcome.Disturbance.Invariant> = performed?.openedContainer == nil ? [] : .opening
        let returned = await returnFront(to: isSurfaced == .success(false) && performed?.activation == nil ? previous : nil, clock: environment.clock)
        let repaired = await withTaskCancellationShield {
            switch after {
            case .success(let after):
                await before.repairDisturbances(
                    after: after, by: process, aimed: performed?.route?.number, granted: consented.union(presented), on: connection, within: environment.policy.inputTiming.settle,
                    clock: environment.clock)
            case .failure(let failure): (disturbances: [ActionStep.StepOutcome.Disturbance](), failure: Optional(failure))
            }
        }
        let failures = [returned.failure, repaired.failure, after.failure == nil ? nil : listed.failure]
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

extension AutomationError { fileprivate var returningFront: Self? { Self(errors.filter { failure in !failure.is(\.frontKept) }) } }
