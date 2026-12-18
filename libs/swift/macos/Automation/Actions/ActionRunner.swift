internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
public import Encoding
internal import Files
public import Foundation
public import Host
internal import Hosting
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

        public func encode(to encoder: any Encoder) throws(EncodingError) {
            try EncodingError.converting(self, at: encoder.codingPath) {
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
    }

    private struct BatchRun {
        let entries: [(outcome: Result<ActionStep.StepOutcome, AutomationError>, opened: [CGWindowID])]
        let shown: [CGWindowID]
        let blockedBy: Int?

        func next(_ outcome: Result<ActionStep.StepOutcome, AutomationError>, showing now: [CGWindowID], blocking: Bool, at offset: Int) -> Self {
            Self(entries: entries + [(outcome, now.filter { number in !shown.contains(number) })], shown: now, blockedBy: blockedBy ?? (blocking ? offset : nil))
        }
    }

    private enum StepRun: Sendable {
        case finished(Result<ActionStep.StepOutcome, AutomationError>)
        case interrupted(AutomationError.Reason)
    }

    private struct BatchReport: Sendable {
        let outcomes: [Result<ActionStep.StepOutcome, AutomationError>]
        let state: InstanceState
        let diagnosis: PerformedAction.Diagnosis?
        let released: [AutomationError]
    }

    // --- [ACTING]

    @concurrent private nonisolated func act(
        _ steps: [ActionStep], policy: ActionPolicy, clock: some Clock<Duration>, stepping: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws(AutomationError) -> BatchReport {
        try await self.step { [self] in
            let process = instance.process
            let started =
                policy.observations.contains(.diagnostics)
                ? (at: Date.now, usage: Result { () throws(Errno) in try ResourceUsage(of: process) }, load: Result { () throws(HostError) in try SystemLoad() }) : nil
            let environment = ActionStep.InputEnvironment(policy: policy, clock: clock)
            let clipboard = await pasteboardReference
            let batch = await steps.enumerated().async.reduce(BatchRun(entries: [], shown: popUps(), blockedBy: nil)) { batch, indexed in
                let outcome: Result<ActionStep.StepOutcome, AutomationError> =
                    switch batch.blockedBy {
                    case let blocked?: .success(ActionStep.StepOutcome(proof: .skipped, blockedBy: blocked))
                    case nil: await run(indexed, clipboard: clipboard, environment: environment, stepping: stepping)
                    }
                let stopping = await closed
                let blocking: Bool =
                    switch (outcome, policy.batch, Task.isCancelled || stopping) {
                    case (_, _, true): true
                    case (.failure(let failure), _, false) where failure.reason == .system(.noSuchProcess) || failure.reason == .cancelled: true
                    case (.success(let evidence), _, false) where evidence.proof == .exit: true
                    case (.failure, .sequential, false): true
                    case (.success(let evidence), .sequential, false) where evidence.proof == .unanswered: true
                    case (.success(let evidence), .sequential, false) where evidence.proof == .posted && evidence.tried.last?.failure.reason == .unansweredMayHaveRun: true
                    case (.failure, .independent, false), (.success, _, false): false
                    }
                return batch.next(outcome, showing: batch.blockedBy == nil ? popUps() : batch.shown, blocking: blocking, at: indexed.offset)
            }
            let contacts = environment.held.withLock { held in exchange(&held, with: [:]) }
            let released = withTaskCancellationShield { contacts.values.reversed().flatMap { holding in holding.release.post().errors } }
            let open = Set(popUps())
            let outcomes = batch.entries.map { outcome, opened in
                outcome.map { delivery in delivery.with { updated in updated.popUps = opened.map { number in ActionStep.StepOutcome.PopUp(window: number, closed: !open.contains(number)) } } }
            }
            let state = await update(reconciling: false)
            let stalled = (state[case: \.running]?.status ?? .responding) != .responding
            let missed = outcomes.contains { outcome in (outcome[case: \.success]?.proof ?? .unanswered) == .unanswered }
            let diagnosis: PerformedAction.Diagnosis? =
                switch stalled || missed ? started : nil {
                case let started?:
                    PerformedAction.Diagnosis(
                        usage: EncodedResult(started.usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                        powerAssertions: EncodedResult(Result { () throws(HostError) in try SystemSleep.assertions(of: process) }),
                        load: EncodedResult(started.load.flatMap { start in Result { () throws(HostError) in try SystemLoad.Interval(since: start) } }),
                        faults: EncodedResult(await Result { () async throws(HostingError) in try await LogEntry.history(of: .process(process), since: started.at, limit: .max, levels: [.fault]) }))
                case nil: nil
                }
            return BatchReport(outcomes: outcomes, state: state, diagnosis: diagnosis, released: released)
        }
    }

    private nonisolated func run(
        _ indexed: (offset: Int, element: ActionStep), clipboard: Int?, environment: ActionStep.InputEnvironment<some Clock<Duration>>, stepping: (Int) -> Void
    ) async -> Result<ActionStep.StepOutcome, AutomationError> {
        stepping(indexed.offset)
        let step = indexed.element
        let exits = live.stream()
        let stops = stopping.stream()
        return await withTaskGroup(of: StepRun?.self) { group in
            group.addTask { [self] in
                await .finished(
                    Result { () async throws(AutomationError) in
                        try await requireOpen()
                        let process = instance.process.pid
                        let previous = try RunningApplication.front.flatMap { front in front.process.pid == process ? nil : front }
                        let before = previous.map { _ in connection.transientWindows(of: process) }
                        let stood = try Standing()
                        let ran = await Result { () async throws(AutomationError) in try await step.run(on: self, clipboard: clipboard, environment: environment) }
                        let landed = Result { () throws(AutomationError) in try Standing() }
                        let surfaced = before.map { held in !connection.transientWindows(of: process).isSubset(of: held) } ?? true
                        let returned = await Result { () async throws(AutomationError) -> ActivationState? in
                            switch surfaced || ran[case: \.success]?.activation != nil ? nil : previous {
                            case let back?: try await restoreFront(to: back, clock: environment.clock)
                            case nil: nil
                            }
                        }
                        let consented: Set<ActionStep.StepOutcome.Disturbance.Invariant> = environment.policy.foreground == nil ? [] : .foreground
                        let opened: Set<ActionStep.StepOutcome.Disturbance.Invariant> = ran[case: \.success]?.openedContainer == nil ? [] : .opening
                        let kept = await Result { () async throws(AutomationError) in
                            try await stood.repaired(
                                to: landed.get(), by: process, aimed: ran[case: \.success]?.route?.number, granted: consented.union(opened), on: connection,
                                within: environment.policy.inputTiming.settle, clock: environment.clock)
                        }
                        return try ran.get().with { taken in
                            taken.activation = returned[case: \.success].flatMap(\.self) ?? taken.activation
                            taken.restored = AutomationError.joined([taken.restored, returned[case: \.failure], kept[case: \.failure]])
                            taken.disturbed = kept[case: \.success] ?? []
                        }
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
                let interruption = AutomationError(reason)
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
                case (.cancelled, let result?) where result[case: \.failure]?.reason != .cancelled: result
                default: .failure(interruption)
                }
            case nil: return .failure(.init(.cancelled))
            }
        }
    }

    private nonisolated func popUps() -> [CGWindowID] {
        let level = CGWindowLevelForKey(.popUpMenuWindow)
        return InstanceState.Window.listed(in: connection, of: instance.process.pid, reading: []) { row in row.onScreen && row.layer >= level }.map(\.number)
    }

    // --- [PERFORMING]

    public nonisolated func perform(
        _ steps: [ActionStep], record options: Recording.Options? = nil, policy: ActionPolicy = ActionPolicy(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(AutomationError) -> PerformedAction {
        try await requireOpen()
        let limits: [Double] = [
            Double(policy.stepLimit), Double(policy.rowSearchBudget), Double(policy.menuDepth), Double(policy.hostDepth), Double(policy.landingTolerance), Double(policy.frameTolerance),
            Double(policy.resizeMargin)
        ]
        switch (limits.first(where: { value in !value.isFinite || value < 0 }), policy.through) {
        case (let value?, _): throw .init(.invalidValue(.number(value)))
        case (nil, .source): throw .init(.invalidValue(.text(InputRoute.Kind.source.rawValue)))
        case (nil, _): ()
        }
        let cancelled = AutomationError(.cancelled)
        return try await actionTurns.perform(for: 0, cancelled: cancelled) { [self] () async throws(AutomationError) -> PerformedAction in
            try await requireOpen()
            let observations = policy.observations
            let readsPasteboard = !observations.isDisjoint(with: [.pasteboard, .pasteboardText])
            let before = readsPasteboard ? NSPasteboard.general.changeCount : nil
            let pid = instance.process.pid
            let previous: RunningApplication? = try observations.contains(.foreground) ? RunningApplication.front.flatMap { front in front.process.pid == pid ? nil : front } : nil
            let work = { () async throws(AutomationError) in
                let run = { () async -> (Result<BatchReport, AutomationError>, Result<[Recording.KeyFrame], AutomationError>?, AutomationError?) in
                    let executed: (Result<BatchReport, AutomationError>, Result<[Recording.KeyFrame], AutomationError>?, AutomationError?) =
                        switch options {
                        case let options?:
                            await self.record(options, unrecorded: .run) { began async throws(AutomationError) in try await self.act(steps, policy: policy, clock: clock, stepping: began) }
                        case nil: (await Result { () async throws(AutomationError) in try await self.act(steps, policy: policy, clock: clock) }, nil, nil)
                        }
                    let opened = executed.0[case: \.success]?.outcomes.contains { outcome in outcome[case: \.success]?.openedContainer != nil } == true
                    let returning: RunningApplication? =
                        switch (previous, opened) {
                        case (let app?, false): await self.hasTransientSurface ? nil : app
                        case (nil, _), (_, true): nil
                        }
                    let restored: Result<ActivationState?, AutomationError> = await withTaskCancellationShield {
                        await Result { () async throws(AutomationError) -> ActivationState? in
                            switch returning {
                            case let back?: try await self.restoreFront(to: back, clock: clock)
                            case nil: nil
                            }
                        }
                    }
                    let refreshed: Result<BatchReport, AutomationError> =
                        switch (executed.0, restored[case: \.success].flatMap(\.self)) {
                        case (.success(let report), let back?):
                            .success(
                                BatchReport(
                                    outcomes: back == .restored(back: true)
                                        ? report.outcomes.map { entry in
                                            entry.map { outcome in
                                                outcome.with { updated in
                                                    updated.restored = updated.restored.flatMap { error in
                                                        switch error.reason {
                                                        case .frontKept: nil
                                                        case .attempts(let failures): AutomationError.joined(failures.map { inner in inner.reason.is(\.frontKept) ? nil : inner })
                                                        default: error
                                                        }
                                                    }
                                                }
                                            }
                                        } : report.outcomes, state: await self.update(reconciling: false), diagnosis: report.diagnosis, released: report.released))
                        default: executed.0
                        }
                    return (refreshed, executed.1, AutomationError.joined([executed.2, restored[case: \.failure]]))
                }
                return try await observations.contains(.foreground)
                    ? self.foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }, run) : (value: Result<_, Never>.success(run()), released: AutomationError?.none)
            }
            let observed = try await observations.contains(.files) ? FileEvent.written(await documentFiles, during: work) : nil
            let hold =
                switch observed {
                case let observed?: observed.value
                case nil: try await work()
                }
            let written = observed.map { monitored in monitored.written.mapError { error in AutomationError(.file(error)) } }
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
                        return switch snapshot.changeCount {
                        case change.after: snapshot
                        case _: throw .init(.readBack(.number(Double(snapshot.changeCount))))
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
