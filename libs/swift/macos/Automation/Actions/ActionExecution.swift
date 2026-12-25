internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct ReadyStep {
        var planned: Planned
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var landing: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var unrestored: AutomationError?
        var aimed: Int?
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    func run(on session: ApplicationSession, clipboard: Int?, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> StepOutcome {
        let allowed = InputRoute.Kind.allowed(from: from, through: environment.policy.through)
        switch (from, allowed.isEmpty) {
        case (.source, _), (_, true): throw .undelivered(routes: [.init(route: from ?? .accessibility, failure: .refused)])
        case (_, false): ()
        }
        let (focus, waypoints): (Int?, [PointerTarget]) =
            switch action {
            case .input(_, let path, let focus, _, _, _, _, _): (focus, path)
            case .arrange, .press, .set, .copy, .select, .replace: (action.ref, [])
            }
        let path = waypoints.compactMap(\.binding)
        let refs = [focus].compactMap(\.self) + path
        let scoped = Array(OrderedSet([reference].compactMap(\.self) + waypoints.compactMap { target in target[case: \.scoped] }))
        let bounds = Set(scoped.map(\.binding))
        switch (Task.isCancelled, refs.allSatisfy { ref in ref >= 0 || bounds.contains(ref) }) {
        case (true, _): throw .cancelled
        case (false, false): throw .notOpen(nearest: nil)
        case (false, true): try await session.validate(scoped)
        }
        return switch (action, reference) {
        case (.press(_, let name), let scope?) where (from ?? .accessibility) == .accessibility: try await session.invoke(name, on: scope)
        case (.arrange(let ref, let arrangement, let motion), _): try await session.applyArrangement(arrangement, at: ref, motion: motion, policy: environment.policy, clock: environment.clock)
        case (.set(let ref, let value), _) where ref == clipboard:
            switch value.text {
            case let text?: try await copied(.text(value: text))
            case nil: throw .invalidValue(value)
            }
        case (.copy(let ref, let content), _) where ref == clipboard: try await copied(content)
        case (.copy, _): throw .refused
        default: try await reaching(focus.map { [$0] } ?? path, on: session, environment: environment)
        }
    }

    private func copied(_ content: Pasteboard.Content) async throws(AutomationError) -> StepOutcome {
        try await Pasteboard.write(content, to: .general)
        return StepOutcome(proof: .accepted)
    }

    private func reaching(_ refs: [Int], on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> StepOutcome {
        var closed: [Int] = []
        try await refs.async.forEach { ref async throws(AutomationError) in
            switch await Result(catching: { () async throws(AutomationError) in _ = try await session.resolve(ref, opening: false) }) {
            case .success: ()
            case .failure(let failure) where failure.is(\.notOpen): closed.append(ref)
            case .failure(let failure): throw failure
            }
        }
        let attempt = { () async throws(AutomationError) in try await execute(on: session, environment: environment) }
        switch closed {
        case []: return try await attempt()
        default:
            let scoped = try await session.presenting(
                closed, foreground: environment.policy.foreground, retained: { outcome in outcome.openedContainer != nil }, clock: environment.clock,
                { _ async throws(AutomationError) in try await attempt() })
            return scoped.value.with { outcome in
                outcome.activation = scoped.activation ?? outcome.activation
                outcome.restored = AutomationError([outcome.restored, scoped.restored])
            }
        }
    }

    private func execute(on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> StepOutcome {
        let process = session.instance.process.pid
        let windowRecords = session.connection.windows()
        let changes = await session.messages()
        let placed = await session.placements()
        let initialContainer = await session.container(of: action.ref)
        let scrolled = try await self.scrolled((from ?? .accessibility) == .accessibility ? .writing : .reading, on: session, windowRecords: windowRecords, policy: environment.policy)
        await session.invalidate(window: scrolled?.proof == .value ? scrolled?.host ?? scrolled?.window : nil)
        let prepared: ReadyStep =
            switch (action, scrolled) {
            case (_, .some((_, _, _, let proof?, let report))): ReadyStep(planned: Planned(window: nil, plan: .proven(proof)), revealed: report)
            case (.arrange, _), (.copy, _): throw .refused
            case (.input(let contact, let path, .none, let hold, let modifiers, let schedule, let edges, let windows), let scrolled):
                try await pointing(
                    contact, along: path, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges, windows: windows, after: (scrolled?.window, scrolled?.position ?? []), on: session,
                    windowRecords: windowRecords, environment: environment)
            case (.press(let ref, _), _), (.set(let ref, _), _), (.select(let ref, _), _), (.replace(let ref, _, _), _), (.input(_, _, let ref?, _, _, _, _, _), _):
                try await targeting(ref, on: session, environment: environment)
            }
        let foreign =
            prepared.planned.window.flatMap { number in windowRecords[id: number]?.ownerPID ?? session.connection.window(id: number, reading: [])?.ownerPID }.map { owner in owner != process } ?? false
        let targetContainer = await session.container(of: prepared.aimed) ?? initialContainer
        let target = ApplicationSession.ActionTarget(window: (foreign ? prepared.landing?.host : nil) ?? prepared.planned.window, control: prepared.aimed, container: targetContainer, placed: placed)
        return try await Delivery(
            step: self, session: session, target: target, pictured: session.pictured(prepared.aimed, in: target.window), foreign: foreign, windowRecords: windowRecords, environment: environment
        ).outcome(of: prepared, amid: changes)
    }

    func targeting(_ ref: Int, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> ReadyStep {
        try await session.requireReachable(control: ref, window: nil)
        let opening: (action: NSAccessibility.Action?, validating: Bool)
        let firstPlan = await Result { () async throws(AutomationError) in try await session.plan(self, on: ref, presented: false, policy: environment.policy) }
        let unopened = firstPlan[case: \.failure] == .disabled ? await session.isUnopenedMenuItem(ref) : false
        switch firstPlan {
        case .success(let read):
            switch read.plan[case: \.opening] {
            case let action?: opening = (action, false)
            case nil: return ReadyStep(planned: read, aimed: ref)
            }
        case .failure(let failure) where failure.is(\.notOpen): opening = (nil, false)
        case .failure where unopened: opening = (nil, true)
        case .failure(let failure): throw failure
        }
        let keeping =
            switch action {
            case .press: opening.action != nil
            case .arrange, .set, .copy, .select, .replace, .input: false
            }
        let presented = try await session.presenting([ref], foreground: environment.policy.foreground, by: opening.action, keeping: keeping, validating: opening.validating, clock: environment.clock) {
            containers async throws(AutomationError) in (plan: try await session.plan(self, on: ref, presented: opening.action != nil, policy: environment.policy), shown: containers.last?.ref)
        }
        let shown: Int? = keeping ? presented.value.shown : nil
        let planned = shown != nil && presented.activation == nil ? Planned(window: presented.value.plan.window, plan: .proven(.unchanged)) : presented.value.plan
        return ReadyStep(planned: planned, activation: presented.activation, openedContainer: shown, unrestored: presented.restored, aimed: ref)
    }
}
