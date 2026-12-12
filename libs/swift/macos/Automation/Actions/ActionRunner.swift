internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Desktop
package import Diagnostics
package import Encoding
package import Errors
internal import Files
package import Foundation
package import Host
package import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [TYPES]

    package struct PerformedAction: Encodable, Sendable {
        package struct Diagnosis: Encodable, Sendable {
            package let usage: EncodedResult<ResourceUsage.Interval>
            package let powerAssertions: EncodedResult<[String: [String]]>
            package let load: EncodedResult<SystemLoad.Interval>
            package let faults: EncodedResult<[LogEntry]>
        }

        private enum CodingKeys: CodingKey { case outcomes, state, diagnosis, written, pasteboard, frames, released }

        package let outcomes: [Result<ActionStep.StepOutcome, DomainError<AutomationReason>>]
        package let state: InstanceState
        package let diagnosis: Diagnosis?
        package let written: Result<[URL], DomainError<AutomationReason>>
        package let pasteboard: Result<Pasteboard, DomainError<AutomationReason>>?
        package let frames: Result<[Recording.KeyFrame], DomainError<AutomationReason>>?
        package let released: [DomainError<AutomationReason>]

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(outcomes.map(EncodedResult.init), forKey: .outcomes)
            try fields.encode(state, forKey: .state)
            try fields.encodeIfPresent(diagnosis, forKey: .diagnosis)
            try fields.encode(EncodedResult(written), forKey: .written)
            try fields.encodeIfPresent(pasteboard.map(EncodedResult.init), forKey: .pasteboard)
            try fields.encodeIfPresent(frames.map(EncodedResult.init), forKey: .frames)
            try fields.encode(released, forKey: .released)
        }
    }

    private struct BatchRun {
        let entries: [(outcome: Result<ActionStep.StepOutcome, DomainError<AutomationReason>>, opened: [CGWindowID])]
        let running: (shown: [CGWindowID], events: AsyncStream<Message>?)?
    }

    // --- [ACTING]

    @concurrent private nonisolated func act(
        _ steps: [ActionStep], policy: ActionPolicy, clock: some Clock<Duration>, stepping: @escaping @Sendable (Int) -> Void = { _ in }
    ) async throws(DomainError<AutomationReason>) -> (
        outcomes: [Result<ActionStep.StepOutcome, DomainError<AutomationReason>>], state: InstanceState, diagnosis: PerformedAction.Diagnosis?, released: [DomainError<AutomationReason>]
    ) {
        await watch(.active)
        return try await step { [self] () async throws(DomainError<AutomationReason>) in
            let process = instance.process
            let started = (at: Date.now, usage: Result { () throws(Errno) in try ResourceUsage(of: process) }, load: Result { () throws(DomainError<HostReason>) in try SystemLoad() })
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Acting on process \(process.pid)")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let environment = try await ActionStep.InputEnvironment(for: steps, connection: connection, policy: policy, clock: clock)
            let clipboard = await intern(Pasteboard.locator(of: .general).stored)
            let batch = await steps.enumerated().async.reduce(BatchRun(entries: [], running: (popUps(), nil))) { batch, indexed in
                switch batch.running {
                case let running?: await advance(batch, indexed.element, at: indexed.offset, after: running, clipboard: clipboard, environment: environment, stepping: stepping)
                case nil: batch
                }
            }
            let released = await withTaskCancellationShield { () async -> [DomainError<AutomationReason>] in
                await Array(
                    environment.held.withLock { contacts in exchange(&contacts, with: [:]) }.async.compactMap { [self] contact, holding async -> DomainError<AutomationReason>? in
                        var generator = SystemRandomNumberGenerator()
                        let release = Input(contact: contact, path: holding.path, hold: .zero, modifiers: [], schedule: ActionStep.once, edges: [.up])
                        return
                            switch await Result(catching: { () async throws(DomainError<AutomationReason>) in
                                try await holding.route.post(
                                    environment.timeline(for: [release], clickState: holding.clickState, using: &generator).events, for: process.pid, connection: connection,
                                    timeout: self.policy.messagingTimeout, matching: { _ async throws(DomainError<AutomationReason>) in () }
                                ).restored
                            })
                        {
                        case .success(let restored): restored
                        case .failure(let failure): failure
                        }
                    })
            }
            let open = Set(popUps())
            let outcomes = batch.entries.map { outcome, opened in
                outcome.map { delivery in delivery.with { updated in updated.popUps = opened.map { number in ActionStep.StepOutcome.PopUp(window: number, closed: !open.contains(number)) } } }
            }
            let state = await update()
            let stalled = (state[case: \.running]?.status ?? .responding) != .responding
            let missed = outcomes.contains { outcome in (outcome[case: \.success]?.proof ?? .unanswered) == .unanswered }
            let diagnosis: PerformedAction.Diagnosis? =
                stalled || missed
                ? PerformedAction.Diagnosis(
                    usage: EncodedResult(started.usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                    powerAssertions: EncodedResult(Result { () throws(DomainError<HostReason>) in try SystemSleep.assertions(of: process) }),
                    load: EncodedResult(started.load.flatMap { start in Result { () throws(DomainError<HostReason>) in try SystemLoad.Interval(since: start) } }),
                    faults: EncodedResult(
                        await Result { () async throws(DomainError<DiagnosticReason>) in try await LogEntry.history(of: .process(process), since: started.at, limit: .max, levels: [.fault]) })) : nil
            return (outcomes, state, diagnosis, released)
        }
    }

    private nonisolated func advance(
        _ batch: BatchRun, _ step: ActionStep, at index: Int, after running: (shown: [CGWindowID], events: AsyncStream<Message>?), clipboard: Int,
        environment: ActionStep.InputEnvironment<some Clock<Duration>>, stepping: (Int) -> Void
    ) async -> BatchRun {
        stepping(index)
        let events = await messages()
        let exits = live.stream()
        let ran = await Result(catching: { () async throws(DomainError<AutomationReason>) in
            try await Task.race(
                { [self] () async throws(DomainError<AutomationReason>) -> ActionStep.StepOutcome in
                    switch (running.events, await Result { () async throws(DomainError<AutomationReason>) in try await step.run(on: self, clipboard: clipboard, environment: environment) }) {
                    case (let previous?, .failure(let failure)) where failure.reason.is(\.notOpen):
                        switch try await next({ change in change[case: \.opened]?.container }, in: previous, clock: environment.clock) {
                        case .some: try await step.run(on: self, clipboard: clipboard, environment: environment)
                        case nil: throw failure
                        }
                    case (nil, let first), (.some, let first): try first.get()
                    }
                },
                until: { [self] () async -> Result<ActionStep.StepOutcome, DomainError<AutomationReason>>? in
                    await exits.first { message in message.event?.change.is(\.exited) == true }.map { _ in .failure(.init(subject: instance.displayName, reason: .system(.noSuchProcess))) }
                })
        })
        let (recorded, after): (Result<ActionStep.StepOutcome, DomainError<AutomationReason>>, [CGWindowID]?) =
            switch (step.action, ran) {
            case (_, .success): (ran, popUps())
            case (.arrange, .failure): (ran, nil)
            case (_, .failure(let failure)) where failure.reason == .unansweredMayHaveRun: (.success(ActionStep.StepOutcome(proof: .unanswered)), popUps())
            case (_, .failure(let failure)) where failure.reason == .system(.noSuchProcess) || (failure.reason == .cancelled && instance.process.hasExited):
                (.success(ActionStep.StepOutcome(proof: .exit)), nil)
            case (_, .failure): (ran, nil)
            }
        return BatchRun(entries: batch.entries + [(recorded, after.map { after in after.filter { number in !running.shown.contains(number) } } ?? [])], running: after.map { after in (after, events) })
    }

    private nonisolated func popUps() -> [CGWindowID] {
        InstanceState.Window.listed(in: connection, of: instance.process.pid) { row in row.onScreen && row.layer >= CGWindowLevelForKey(.popUpMenuWindow) }.map(\.number)
    }

    // --- [PERFORMING]

    nonisolated func arrangeWindow(
        at ref: Int, _ arrangement: WindowArrangement, motion: ActionStep.WindowMotion = .immediate, policy: ActionPolicy = ActionPolicy(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(DomainError<AutomationReason>) -> CGRect {
        try LoginSession.require("arranging a window")
        let step = ActionStep.arrange(arrangement, at: ref, motion: motion)
        return switch try await act([step], policy: policy, clock: clock).outcomes.first?.get().frame {
        case let frame?: frame
        case nil: throw DomainError<AutomationReason>(subject: step.description, reason: .absent)
        }
    }

    package nonisolated func perform(
        _ steps: [ActionStep], record options: Recording.Options? = nil, policy: ActionPolicy = ActionPolicy(), clock: some Clock<Duration> = ContinuousClock()
    ) async throws(DomainError<AutomationReason>) -> PerformedAction {
        try LoginSession.require("acting")
        let pid = instance.process.pid
        let (changeCount, selection) = (NSPasteboard.general.changeCount, try Pasteboard.selection(of: pid))
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(DomainError<AutomationReason>) in
            try await foregroundGrant.holding(excluding: { application in application.processIdentifier == pid }) { () async in
                switch options {
                case let options?:
                    await record(options, unrecorded: .run) { began async throws(DomainError<AutomationReason>) in try await self.act(steps, policy: policy, clock: clock, stepping: began) }
                        as (Result<_, DomainError<AutomationReason>>, Result<[Recording.KeyFrame], DomainError<AutomationReason>>?, DomainError<AutomationReason>?)
                case nil:
                    (
                        await Result { () async throws(DomainError<AutomationReason>) in try await act(steps, policy: policy, clock: clock) },
                        Result<[Recording.KeyFrame], DomainError<AutomationReason>>?.none, DomainError<AutomationReason>?.none
                    )
                }
            }
        }
        let (outcome, frames, unrestored) = hold.value.get()
        let acted = try outcome.get()
        let copied: Result<Pasteboard, DomainError<AutomationReason>>? =
            switch await Result(catching: { () async throws(DomainError<AutomationReason>) in try await Pasteboard.copied(to: .general, since: changeCount, by: pid, selected: selection) }) {
            case .success(let read): read.map(Result.success)
            case .failure(let failure): .failure(failure)
            }
        return PerformedAction(
            outcomes: acted.outcomes, state: acted.state, diagnosis: acted.diagnosis, written: written.mapError { error in DomainError<AutomationReason>(subject: instance.displayName, error) },
            pasteboard: copied, frames: frames, released: acted.released + [unrestored, hold.released].compactMap(\.self))
    }
}
