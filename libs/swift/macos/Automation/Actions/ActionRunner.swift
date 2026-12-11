internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
package import CoreGraphics
internal import Desktop
internal import Diagnostics
package import Encoding
internal import Files
package import Errors
internal import Foundation
internal import Host
internal import KeyLayout
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ApplicationSession {
    // --- [TYPES]

    private struct ActionBatchOutcome: Sendable {
        let outcomes: [Result<ActionStep.StepOutcome, DomainError<AutomationReason>>]
        let state: InstanceState
        let diagnosis: PerformedAction.Diagnosis?
        let released: [DomainError<AutomationReason>]
        let completionFailure: DomainError<AutomationReason>?
    }

    package struct PerformedAction: Encodable, Sendable {
        struct Diagnosis: Encodable, Sendable {
            let usage: EncodedResult<ResourceUsage.Interval>
            let powerAssertions: EncodedResult<[String: [String]]>
            let load: EncodedResult<SystemLoad.Interval>
            let faults: EncodedResult<[LogEntry]>
        }

        let outcomes: [EncodedResult<ActionStep.StepOutcome>]
        let state: InstanceState
        let diagnosis: Diagnosis?
        let written: EncodedResult<[URL]>
        let pasteboard: EncodedResult<Pasteboard>?
        let frames: EncodedResult<[Recording.KeyFrame]>?
        let released: [DomainError<AutomationReason>]

        private enum CodingKeys: CodingKey { case outcomes, state, diagnosis, written, pasteboard, frames, released }

        package func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(outcomes, forKey: .outcomes)
            try fields.encode(state, forKey: .state)
            try fields.encodeIfPresent(diagnosis, forKey: .diagnosis)
            try fields.encode(written, forKey: .written)
            try fields.encodeIfPresent(pasteboard, forKey: .pasteboard)
            try fields.encodeIfPresent(frames, forKey: .frames)
            try fields.encode(released.map { EncodedError(error: $0, search: .nest) }, forKey: .released)
        }
    }

    // --- [ACTING]
    @concurrent
    private nonisolated func act(
        _ steps: [ActionStep],
        policy: ActionPolicy,
        stepping: @escaping @Sendable (_ index: Int) -> Void = { _ in },
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(DomainError<AutomationReason>) -> ActionBatchOutcome {
        await setActive()
        return try await step { [self] () async throws(DomainError<AutomationReason>) -> ActionBatchOutcome in
            let process = instance.process
            let diagnostic = DiagnosticSample(process: process)
            guard let source = CGEventSource(stateID: .privateState) else { throw DomainError<AutomationReason>(subject: "private event source", reason: .refused) }
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Acting on process \(process.pid)")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let environment = try await ActionStep.InputEnvironment(for: steps, keyboardType: source.keyboardType, connection: connection, policy: policy)
            let clipboard = await intern([Pasteboard.locator(of: .general)])[0]
            let runner = ActionBatch(
                session: self,
                environment: environment,
                clipboard: clipboard,
                stepping: stepping,
                clock: clock,
                catalog: WindowCatalog(connection: connection),
            )
            let batch = try await runner.run(steps)
            let released = await runner.release()
            let open: Result<Set<CGWindowID>, DomainError<AutomationReason>> =
                if let stopped = batch.stopped { .failure(stopped) } else { Result { () throws(DomainError<AutomationReason>) in try Set(runner.popUps()) } }
            let outcomes = batch.annotated(with: open)
            let last = await update()
            let diagnosis = await diagnostic.diagnosis(for: last, outcomes: outcomes, on: self)
            return ActionBatchOutcome(outcomes: outcomes, state: last, diagnosis: diagnosis, released: released, completionFailure: open[case: \.failure])
        }
    }

    // --- [DIAGNOSIS]

    private struct DiagnosticSample: Sendable {
        let process: ProcessInstance
        let started: Date
        let usage: Result<ResourceUsage, Errno>
        let load: Result<SystemLoad, DomainError<HostReason>>

        init(process: ProcessInstance) {
            self.process = process
            started = .now
            usage = Result { () throws(Errno) in try ResourceUsage(of: process) }
            load = Result { () throws(DomainError<HostReason>) in try SystemLoad() }
        }

        func diagnosis(
            for state: InstanceState,
            outcomes: [Result<ActionStep.StepOutcome, DomainError<AutomationReason>>],
            on session: ApplicationSession,
        ) async -> PerformedAction.Diagnosis? {
            let stalled = state[case: \.running].map { activity in activity.status != .responding } == true
            let missed = outcomes.contains { outcome in outcome[case: \.success].map { delivery in delivery.proof == .unanswered } ?? true }
            guard stalled || missed else { return nil }
            return PerformedAction.Diagnosis(
                usage: EncodedResult(usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                powerAssertions: EncodedResult(Result { () throws(DomainError<HostReason>) in try SystemSleep.assertions(of: process) }),
                load: EncodedResult(load.flatMap { start in Result { () throws(DomainError<HostReason>) in try SystemLoad.Interval(since: start) } }),
                faults: EncodedResult(await session.faults(since: started)),
            )
        }
    }

    // --- [PERFORMING]

    package nonisolated func arrangeWindow(
        at ref: Int,
        _ arrangement: WindowArrangement,
        motion: ActionStep.WindowMotion = .immediate,
        policy: ActionPolicy = ActionPolicy(),
    ) async throws(DomainError<AutomationReason>) -> CGRect {
        try LoginSession.require("arranging a window")
        let step = ActionStep(arranging: arrangement, at: ref, motion: motion)
        let batch = try await act([step], policy: policy)
        guard let frame = try batch.outcomes.first?.get().frame else { throw batch.completionFailure ?? DomainError<AutomationReason>(subject: step.description, reason: .absent) }
        return frame
    }

    package nonisolated func perform(
        steps: [ActionStep],
        record: Recording.Options?,
        policy: ActionPolicy = ActionPolicy(),
    ) async throws(DomainError<AutomationReason>) -> PerformedAction {
        try LoginSession.require("acting")
        let pid = instance.process.pid
        let changeCount: Int = NSPasteboard.general.changeCount
        let selectionBefore: String? =
            switch Result(catching: { () throws(DomainError<AutomationReason>) in
                try AXUIElement.application(for: pid).elements(.focusedUIElement).first?.value(.selectedText)?.text
            }) {
                case .success(let text): text
                case .failure(let error) where error.reason.is(\.notOpen) || error.reason.is(\.unanswered) || error.reason == .accessibility(AccessibilityStatus(.notImplemented)): nil
                case .failure(let error): throw error
            }
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(DomainError<AutomationReason>) in
            try await foregroundGrant.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async in
                    guard let record else {
                        return (
                            await Result { () async throws(DomainError<AutomationReason>) in try await act(steps, policy: policy) }, Result<[Recording.KeyFrame], DomainError<AutomationReason>>?.none,
                            DomainError<AutomationReason>?.none,
                        )
                    }
                    return await self.record(record.source, keyFrames: record.keyFrameLimit, longestSide: record.longestSide, runBodyOnStreamFailure: true) {
                        (began: @escaping @Sendable (Int) -> Void) async throws(DomainError<AutomationReason>) in try await self.act(steps, policy: policy, stepping: began)
                    } as (Result<_, DomainError<AutomationReason>>, Result<[Recording.KeyFrame], DomainError<AutomationReason>>?, DomainError<AutomationReason>?)
                },
            )
        }
        let (outcome, frames, unrestored) = hold.value.get()
        let acted = try outcome.get()
        if let completionFailure = acted.completionFailure { throw completionFailure }
        let copied: Result<Pasteboard, DomainError<AutomationReason>>? =
            switch await Result(catching: { () async throws(DomainError<AutomationReason>) -> Pasteboard? in
                try await Pasteboard(.general, since: changeCount, writer: pid, selectionBefore: selectionBefore)
            }) {
                case .success(let read): read.map { read in .success(read) }
                case .failure(let failure): .failure(failure)
            }
        return PerformedAction(
            outcomes: acted.outcomes.map(EncodedResult.init),
            state: acted.state,
            diagnosis: acted.diagnosis,
            written: EncodedResult(written),
            pasteboard: copied.map(EncodedResult.init),
            frames: frames.map(EncodedResult.init),
            released: acted.released + [unrestored, hold.released].compactMap(\.self),
        )
    }
}
