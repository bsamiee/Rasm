internal import AppKit
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Errors
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ApplicationSession {
    // --- [BATCH_EXECUTION]

    struct BatchRun {
        struct Entry {
            let outcome: Result<ActionStep.StepOutcome, DomainError<AutomationReason>>
            let opened: [CGWindowID]
        }

        let entries: [Entry]
        let stopped: DomainError<AutomationReason>?

        func annotated(with open: Result<Set<CGWindowID>, DomainError<AutomationReason>>) -> [Result<ActionStep.StepOutcome, DomainError<AutomationReason>>] {
            switch open {
                case .success(let windows):
                    entries.map { entry in
                        guard !entry.opened.isEmpty else { return entry.outcome }
                        return entry.outcome.map { outcome in
                            outcome.with { updated in
                                updated.popUps = entry.opened.map { number in ActionStep.StepOutcome.PopUp(window: number, closed: !windows.contains(number)) }
                            }
                        }
                    }
                case .failure: entries.map(\.outcome)
            }
        }
    }

    struct ActionBatch<ClockType: Clock & Sendable>: Sendable where ClockType.Duration == Duration {
        let session: ApplicationSession
        let environment: ActionStep.InputEnvironment
        let clipboard: Int
        let stepping: @Sendable (Int) -> Void
        let clock: ClockType
        let catalog: WindowCatalog
        let held = ActionStep.HeldContacts()

        private var process: ProcessInstance { session.instance.process }

        func popUps() throws(DomainError<AutomationReason>) -> [CGWindowID] {
            let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, catalog: catalog, of: process.pid)
            return rows.filter { row in row.layer >= CGWindowLevelForKey(.popUpMenuWindow) }.map(\.number)
        }

        private func execute(
            _ step: ActionStep,
            using generator: SystemRandomNumberGenerator,
        ) async -> Result<ActionStep.StepRun, DomainError<AutomationReason>> {
            let exits = await session.messages(replaying: false)
            return await Result { () async throws(DomainError<AutomationReason>) in
                try await Task.race(
                    { () async throws(DomainError<AutomationReason>) in
                        try await step.run(on: session, clipboard: clipboard, environment: environment, held: held, generator: generator, clock: clock)
                    },
                    until: { () async -> Result<ActionStep.StepRun, DomainError<AutomationReason>>? in
                        let exited = await exits.first { message in message[case: \.event]?.change.is(\.exited) == true }
                        guard exited != nil else { return nil }
                        return .failure(DomainError<AutomationReason>(subject: session.instance.displayName, reason: .system(.noSuchProcess)))
                    },
                )
            }
        }

        func run(_ steps: [ActionStep]) async throws(DomainError<AutomationReason>) -> BatchRun {
            var shown = try popUps()
            var previous: AsyncStream<Message>?
            var entries: [BatchRun.Entry] = []
            var generator = SystemRandomNumberGenerator()
            for (index, step) in steps.enumerated() {
                stepping(index)
                let events = await session.messages()
                let initialRun = await execute(step, using: generator)
                let notOpen = initialRun[case: \.failure]?.reason.is(\.notOpen) == true
                let reopened: Result<Bool, DomainError<AutomationReason>>? =
                    if let previous, notOpen {
                        await Result { () async throws(DomainError<AutomationReason>) -> Bool in
                            let opened: Void? = try await session.next({ change in change[case: \.opened] == nil ? nil : () }, in: previous, clock: clock)
                            return opened != nil
                        }
                    } else {
                        nil
                    }
                if case .failure(let failure) = reopened {
                    return BatchRun(entries: entries, stopped: failure)
                }
                let finalRun = if case .success(true) = reopened { await execute(step, using: generator) } else { initialRun }
                let outcome: Result<ActionStep.StepOutcome, DomainError<AutomationReason>> = finalRun.map(\.outcome)
                generator = finalRun[case: \.success]?.generator ?? generator
                let reason: AutomationReason? = if case .arrange = step.action { nil } else { outcome[case: \.failure]?.reason }
                let ended: ActionStep.StepOutcome.Proof? =
                    switch (reason == .unansweredMayHaveRun, reason == .system(.noSuchProcess) || reason == .cancelled && process.hasExited) {
                        case (true, _): .unanswered
                        case (_, true): .exit
                        case (false, false): nil
                    }
                let recorded: Result<ActionStep.StepOutcome, DomainError<AutomationReason>> =
                    ended.map { proof in .success(ActionStep.StepOutcome(proof: proof)) } ?? outcome
                guard case .success(let delivery) = recorded, delivery.proof != .exit else {
                    entries.append(BatchRun.Entry(outcome: recorded, opened: []))
                    break
                }
                switch Result(catching: { () throws(DomainError<AutomationReason>) in try popUps() }) {
                    case .success(let after):
                        entries.append(BatchRun.Entry(outcome: recorded, opened: after.filter { number in !shown.contains(number) }))
                        shown = after
                        previous = events
                    case .failure(let error):
                        entries.append(BatchRun.Entry(outcome: recorded, opened: []))
                        return BatchRun(entries: entries, stopped: error)
                }
            }
            return BatchRun(entries: entries, stopped: nil)
        }

        func release() async -> [DomainError<AutomationReason>] {
            await withTaskCancellationShield { () async -> [DomainError<AutomationReason>] in
                let contacts: [Input.Contact: ActionStep.HeldContact] = held.state.withLock { contacts in exchange(&contacts, with: [:]) }
                let sessionConnection = session.connection
                return await Array(
                    contacts.async.compactMap { contact, heldContact async -> DomainError<AutomationReason>? in
                        var releaseGenerator = SystemRandomNumberGenerator()
                        let release = Input(contact: contact, path: heldContact.path, hold: .zero, modifiers: [], schedule: ActionStep.once, edges: [.up])
                        let posted: Result<DomainError<AutomationReason>?, DomainError<AutomationReason>> = await Result {
                            () async throws(DomainError<AutomationReason>) -> DomainError<AutomationReason>? in
                            try await heldContact.route.post(
                                environment.timeline(for: [release], clickState: heldContact.clickState, using: &releaseGenerator).events,
                                for: process.pid,
                                connection: sessionConnection,
                                timeout: session.policy.messagingTimeout,
                                cursorRestore: true,
                                matching: { _ async throws(DomainError<AutomationReason>) in () },
                            ).restored
                        }
                        return posted[case: \.success] ?? posted[case: \.failure]
                    }
                )
            }
        }
    }
}
