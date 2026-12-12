internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Desktop
package import Hosting
public import Encoding
internal import Files
public import Foundation
public import Host
internal import OrderedCollections
public import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [TYPES]

    public struct PerformedAction: Encodable, Sendable {
        public struct Diagnosis: Encodable, Sendable {
            public let usage: EncodedResult<ResourceUsage.Interval>
            public let powerAssertions: EncodedResult<[String: [String]]>
            public let load: EncodedResult<SystemLoad.Interval>
            let faults: EncodedResult<[LogEntry]>
        }

        public struct PasteboardChange: Encodable, Sendable {
            public enum Attribution: String, Encodable, Sendable { case unknown }

            public let before: Int
            public let after: Int
            public let attribution: Attribution
        }

        private enum CodingKeys: CodingKey { case outcomes, state, diagnosis, written, pasteboard, pasteboardChange, frames, released }

        public let outcomes: [Result<ActionStep.StepOutcome, DomainError<AutomationReason>>]
        public let state: InstanceState
        public let diagnosis: Diagnosis?
        public let written: Result<[URL], DomainError<AutomationReason>>?
        public let pasteboard: Result<Pasteboard, DomainError<AutomationReason>>?
        public let pasteboardChange: PasteboardChange?
        public let frames: Result<[Recording.KeyFrame], DomainError<AutomationReason>>?
        public let released: [DomainError<AutomationReason>]

        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(outcomes.map(EncodedResult.init), forKey: .outcomes)
            try fields.encode(state, forKey: .state)
            try fields.encodeIfPresent(diagnosis, forKey: .diagnosis)
            try fields.encodeIfPresent(written.map(EncodedResult.init), forKey: .written)
            try fields.encodeIfPresent(pasteboard.map(EncodedResult.init), forKey: .pasteboard)
            try fields.encodeIfPresent(pasteboardChange, forKey: .pasteboardChange)
            try fields.encodeIfPresent(frames.map(EncodedResult.init), forKey: .frames)
            try fields.encode(released, forKey: .released)
        }
    }

    private struct BatchRun {
        var entries: [(outcome: Result<ActionStep.StepOutcome, DomainError<AutomationReason>>, opened: [CGWindowID])]
        var current: [CGWindowID]
        var blockedBy: Int?
    }

    private enum StepRun: Sendable {
        case finished(Result<ActionStep.StepOutcome, DomainError<AutomationReason>>)
        case interrupted(AutomationReason)
    }

    private struct BatchReport: Sendable {
        let outcomes: [Result<ActionStep.StepOutcome, DomainError<AutomationReason>>]
        let state: InstanceState
        let diagnosis: PerformedAction.Diagnosis?
        let released: [DomainError<AutomationReason>]
    }

    // --- [ACTING]

    @concurrent private nonisolated func act(
        _ steps: [ActionStep], policy: ActionPolicy, clock: some Clock<Duration>, stepping: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws(DomainError<AutomationReason>) -> BatchReport {
        try await self.step { [self] () async throws(DomainError<AutomationReason>) in
            let process = instance.process
            let started =
                policy.observations.contains(.diagnostics)
                ? (at: Date.now, usage: Result { () throws(Errno) in try ResourceUsage(of: process) }, load: Result { () throws(DomainError<HostReason>) in try SystemLoad() }) : nil
            let environment = ActionStep.InputEnvironment(connection: connection, policy: policy, clock: clock)
            let clipboard = await pasteboardReference
            let batch = await steps.enumerated().async.reduce(BatchRun(entries: [], current: popUps())) { batch, indexed in
                let outcome: Result<ActionStep.StepOutcome, DomainError<AutomationReason>>
                switch batch.blockedBy {
                case let blocked?: outcome = .success(ActionStep.StepOutcome(proof: .skipped, blockedBy: blocked))
                case nil:
                    stepping(indexed.offset)
                    outcome = await run(indexed.element, clipboard: clipboard, environment: environment)
                }
                let shown = batch.blockedBy == nil ? popUps() : batch.current
                let stopping = await closed
                var recorded = batch
                let before = Set(batch.current)
                recorded.entries.append((outcome, shown.filter { number in !before.contains(number) }))
                recorded.current = shown
                recorded.blockedBy =
                    batch.blockedBy
                    ?? {
                        switch (outcome, policy.batch, Task.isCancelled || stopping) {
                        case (_, _, true): indexed.offset
                        case (.failure(let failure), _, false) where failure.reason == .system(.noSuchProcess) || failure.reason == .cancelled: indexed.offset
                        case (.success(let evidence), _, false) where evidence.proof == .exit: indexed.offset
                        case (.failure, .sequential, false): indexed.offset
                        case (.success(let evidence), .sequential, false) where evidence.proof == .unanswered: indexed.offset
                        case (.success(let evidence), .sequential, false) where evidence.proof == .posted && evidence.tried.last?.failure.reason == .unansweredMayHaveRun: indexed.offset
                        case (.failure, .independent, false), (.success, _, false): nil
                        }
                    }()
                return recorded
            }
            let contacts = environment.held.withLock { held in exchange(&held, with: [:]) }
            let released = withTaskCancellationShield { contacts.values.reversed().flatMap { holding in holding.release.post().errors } }
            let open = Set(popUps())
            let outcomes = batch.entries.map { outcome, opened in
                outcome.map { delivery in delivery.with { updated in updated.popUps = opened.map { number in ActionStep.StepOutcome.PopUp(window: number, closed: !open.contains(number)) } } }
            }
            let state = await update()
            let stalled = (state[case: \.running]?.status ?? .responding) != .responding
            let missed = outcomes.contains { outcome in (outcome[case: \.success]?.proof ?? .unanswered) == .unanswered }
            let diagnosis: PerformedAction.Diagnosis? =
                switch stalled || missed ? started : nil {
                case let started?:
                    PerformedAction.Diagnosis(
                        usage: EncodedResult(started.usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                        powerAssertions: EncodedResult(Result { () throws(DomainError<HostReason>) in try SystemSleep.assertions(of: process) }),
                        load: EncodedResult(started.load.flatMap { start in Result { () throws(DomainError<HostReason>) in try SystemLoad.Interval(since: start) } }),
                        faults: EncodedResult(
                            await Result { () async throws(DomainError<DiagnosticReason>) in try await LogEntry.history(of: .process(process), since: started.at, limit: .max, levels: [.fault]) }))
                case nil: nil
                }
            return BatchReport(outcomes: outcomes, state: state, diagnosis: diagnosis, released: released)
        }
    }

    private nonisolated func run(
        _ step: ActionStep, clipboard: Int?, environment: ActionStep.InputEnvironment<some Clock<Duration>>
    ) async -> Result<ActionStep.StepOutcome, DomainError<AutomationReason>> {
        let exits = live.stream()
        let stops = stopping.stream()
        return await withTaskGroup(of: StepRun?.self) { group in
            group.addTask { [self] in
                await .finished(
                    Result { () async throws(DomainError<AutomationReason>) in
                        try await requireOpen()
                        return try await step.run(on: self, clipboard: clipboard, environment: environment)
                    })
            }
            group.addTask { await exits.first { message in message.event?.change.is(\.exited) == true }.map { _ in .interrupted(.system(.noSuchProcess)) } }
            group.addTask { [instance] in
                _ = await stops.first { _ in true }
                return Task.isCancelled ? nil : .interrupted(instance.process.hasExited ? .system(.noSuchProcess) : .cancelled)
            }
            defer { group.cancelAll() }
            switch await group.compactMap(\.self).first(where: { _ in true }) {
            case .finished(let result): return result
            case .interrupted(let reason):
                group.cancelAll()
                let interruption = DomainError<AutomationReason>(subject: instance.displayName, reason: reason)
                let finished = await group.compactMap { run in
                    switch run {
                    case .finished(let result): result
                    case .interrupted, nil: nil
                    }
                }.first(where: { _ in true })
                return switch (reason, finished) {
                case (.system(.noSuchProcess), .success(let outcome)):
                    .success(
                        outcome.with { evidence in
                            evidence.proof = .exit
                            evidence.tried.append(ActionStep.StepOutcome.Attempt(route: evidence.route?.kind ?? .accessibility, failure: interruption))
                        })
                case (.system(.noSuchProcess), .failure(let failure)) where failure.reason != .cancelled:
                    .success(ActionStep.StepOutcome(proof: .exit, tried: [interruption, failure].map { failure in ActionStep.StepOutcome.Attempt(route: .accessibility, failure: failure) }))
                case (.cancelled, let result?) where result.error?.reason != .cancelled: result
                default: .failure(interruption)
                }
            case nil: return .failure(.init(subject: step.description, reason: .cancelled))
            }
        }
    }

    private nonisolated func popUps() -> [CGWindowID] {
        InstanceState.Window.listed(in: connection, of: instance.process.pid) { row in row.onScreen && row.layer >= CGWindowLevelForKey(.popUpMenuWindow) }.map(\.number)
    }

    // --- [PERFORMING]

    nonisolated func arrangeWindow(
        at ref: Int, _ arrangement: WindowArrangement, motion: ActionStep.WindowMotion = .immediate, policy: ActionPolicy = ActionPolicy(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(DomainError<AutomationReason>) -> CGRect {
        let step = ActionStep.arrange(arrangement, at: ref, motion: motion)
        let outcome = try await perform([step], policy: policy, clock: clock).outcomes.first?.get()
        return switch (outcome?.proof, outcome?.frame) {
        case (.value, let frame?): frame
        default: throw outcome?.tried.last?.failure ?? .init(subject: step.description, reason: .absent)
        }
    }

    public nonisolated func perform(
        _ steps: [ActionStep], record options: Recording.Options? = nil, policy: ActionPolicy = ActionPolicy(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(DomainError<AutomationReason>) -> PerformedAction {
        try await requireOpen()
        let limits: [(name: String, value: Double)] = [
            ("step limit", Double(policy.stepLimit)), ("row search budget", Double(policy.rowSearchBudget)), ("menu depth", Double(policy.menuDepth)), ("host depth", Double(policy.hostDepth)),
            ("landing tolerance", Double(policy.landingTolerance)), ("frame tolerance", Double(policy.frameTolerance))
        ]
        let invalid = limits.first { field in !field.value.isFinite || field.value < 0 }
        switch invalid {
        case let field?: throw .init(subject: field.name, reason: .invalidValue(.number(field.value)))
        case nil: break
        }
        switch policy.through {
        case .source: throw .init(subject: "action route ceiling", reason: .invalidValue(.text(InputRoute.Kind.source.rawValue)))
        case .accessibility, .process, .window, .focused, .system, nil: break
        }
        let cancelled = DomainError<AutomationReason>(subject: instance.displayName, reason: .cancelled)
        return try await actionTurns.perform(for: 0, cancelled: cancelled) { [self] () async throws(DomainError<AutomationReason>) -> PerformedAction in
            try await requireOpen()
            let observations = policy.observations
            let readsPasteboard = !observations.isDisjoint(with: [.pasteboard, .pasteboardText])
            let before = readsPasteboard ? NSPasteboard.general.changeCount : nil
            let pid = instance.process.pid
            let work = { () async throws(DomainError<AutomationReason>) in
                let run = { () async -> (Result<BatchReport, DomainError<AutomationReason>>, Result<[Recording.KeyFrame], DomainError<AutomationReason>>?, DomainError<AutomationReason>?) in
                    switch options {
                    case let options?:
                        await self.record(options, unrecorded: .run) { began async throws(DomainError<AutomationReason>) in try await self.act(steps, policy: policy, clock: clock, stepping: began) }
                    case nil: (await Result { () async throws(DomainError<AutomationReason>) in try await self.act(steps, policy: policy, clock: clock) }, nil, nil)
                    }
                }
                return switch observations.contains(.foreground) {
                case true: try await self.foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }, run)
                case false: (value: Result<_, Never>.success(await run()), released: DomainError<AutomationReason>?.none)
                }
            }
            let observed = try await observations.contains(.files) ? FileEvent.written(await documentFiles, during: work) : nil
            let hold =
                switch observed {
                case let observed?: observed.value
                case nil: try await work()
                }
            let written = observed.map { monitored in monitored.written.mapError { error in DomainError<AutomationReason>(subject: instance.displayName, error) } }
            let (outcome, frames, unrestored) = hold.value.get()
            let acted = try outcome.get()
            let change = before.flatMap { baseline in
                let after = NSPasteboard.general.changeCount
                return baseline == after ? nil : PerformedAction.PasteboardChange(before: baseline, after: after, attribution: .unknown)
            }
            let snapshot: Result<Pasteboard, DomainError<AutomationReason>>? =
                switch change {
                case let change?:
                    await Result { () async throws(DomainError<AutomationReason>) in
                        let snapshot = try await Pasteboard(reading: observations.contains(.pasteboardText))
                        return switch snapshot.changeCount {
                        case change.after: snapshot
                        case _: throw .init(subject: NSPasteboard.Name.general.rawValue, reason: .readBack(.number(Double(snapshot.changeCount))))
                        }
                    }
                case nil: nil
                }
            return PerformedAction(
                outcomes: acted.outcomes, state: acted.state, diagnosis: acted.diagnosis, written: written, pasteboard: snapshot, pasteboardChange: change, frames: frames,
                released: acted.released + [unrestored, hold.released].compactMap(\.self))
        }
    }
}
