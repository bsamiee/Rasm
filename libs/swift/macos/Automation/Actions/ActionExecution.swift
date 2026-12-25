internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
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
        var aimed: ElementReference?
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    func run(
        on session: ApplicationSession, among windowRecords: IdentifiedArrayOf<WindowRecord>, clipboard: ElementReference?, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> StepOutcome {
        let allowed = InputRoute.Kind.allowed(from: from, through: environment.policy.through)
        switch (from, allowed.isEmpty) {
        case (.source, _), (_, true): throw .undelivered(routes: [.init(route: from ?? .accessibility, failure: .refused)])
        case (_, false): ()
        }
        try AutomationError.checkCancellation()
        return switch (action, target) {
        case (.press(let name), let target?) where target.bound != nil && (from ?? .accessibility) == .accessibility: try await session.invoke(name, on: target)
        case (.arrange(let arrangement, let motion), let target?):
            try await session.applyArrangement(arrangement, at: target, among: windowRecords, motion: motion, policy: environment.policy, clock: environment.clock)
        case (.set(let value), let target?) where target == clipboard:
            switch value.text {
            case let text?: try await copied(.text(value: text))
            case nil: throw .invalidValue(value)
            }
        case (.copy(let content), let target?) where target == clipboard: try await copied(content)
        case (.copy, _): throw .refused
        case (.input(let input, _), nil): try await reaching(input.path.compactMap { point in point.element }, among: windowRecords, on: session, environment: environment)
        case (_, _): try await reaching([target].compactMap(\.self), among: windowRecords, on: session, environment: environment)
        }
    }

    private func copied(_ content: Pasteboard.Content) async throws(AutomationError) -> StepOutcome {
        try await Pasteboard.write(content, to: .general)
        return StepOutcome(proof: .accepted)
    }

    private func reaching(
        _ targets: [ElementReference], among windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> StepOutcome {
        var closed: [Int] = []
        try await targets.async.forEach { target async throws(AutomationError) in
            switch (await Result(catching: { () async throws(AutomationError) in _ = try await session.resolve(target, opening: false) }), target) {
            case (.success, _): ()
            case (.failure(let failure), .control(let ref)) where failure.is(\.notOpen): closed.append(ref)
            case (.failure(let failure), _): throw failure
            }
        }
        switch closed {
        case []: return try await execute(among: windowRecords, on: session, environment: environment)
        default:
            let scoped = try await session.presenting(
                closed, foreground: environment.policy.foreground, retained: { outcome in outcome.openedContainer != nil }, clock: environment.clock,
                { _ async throws(AutomationError) in try await execute(among: AutomationError.catching { try session.connection.windows() }, on: session, environment: environment) })
            return scoped.value.with { outcome in
                outcome.activation = scoped.activation ?? outcome.activation
                outcome.restored = AutomationError([outcome.restored, scoped.restored])
            }
        }
    }

    private func execute(
        among windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> StepOutcome {
        let process = session.instance.process.pid
        let changes = await session.messages()
        let placed = await session.placements()
        let initialContainer = await session.container(of: aimed)
        let scrolled = try await self.scrolled((from ?? .accessibility) == .accessibility ? .writing : .reading, on: session, windowRecords: windowRecords, policy: environment.policy)
        await session.invalidate(window: scrolled?.proof == .value ? scrolled?.host ?? scrolled?.window : nil)
        let prepared: ReadyStep =
            switch (action, target, scrolled) {
            case (_, _, .some((_, _, _, let proof?, let report))): ReadyStep(planned: Planned(window: nil, plan: .proven(proof)), revealed: report)
            case (.input(let input, let windows), nil, let scrolled):
                try await pointing(input, in: windows, after: (scrolled?.window, scrolled?.position ?? []), on: session, windowRecords: windowRecords, environment: environment)
            case (.press, let target?, _), (.set, let target?, _), (.select, let target?, _), (.replace, let target?, _), (.input, let target?, _):
                try await targeting(target, among: windowRecords, on: session, environment: environment)
            case (.arrange, _, _), (.copy, _, _), (_, nil, _): throw .refused
            }
        let foreign =
            prepared.planned.window.flatMap { number in windowRecords[id: number]?.ownerPID ?? (try? session.connection.window(id: number, reading: []))?.ownerPID }.map { owner in owner != process }
            ?? false
        let targetContainer = await session.container(of: prepared.aimed) ?? initialContainer
        let receiver = ApplicationSession.ActionTarget(window: (foreign ? prepared.landing?.host : nil) ?? prepared.planned.window, control: prepared.aimed, container: targetContainer, placed: placed)
        return try await Delivery(
            step: self, session: session, target: receiver, pictured: session.pictured(prepared.aimed, in: receiver.window), foreign: foreign, windowRecords: windowRecords, environment: environment
        ).outcome(of: prepared, amid: changes)
    }

    func targeting(
        _ target: ElementReference, among windowRecords: IdentifiedArrayOf<WindowRecord>, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> ReadyStep {
        try await session.requireReachable(control: target, window: nil)
        let opening: (action: NSAccessibility.Action?, validating: Bool)
        let firstPlan = await Result { () async throws(AutomationError) in try await session.plan(self, on: target, among: windowRecords, presented: false, policy: environment.policy) }
        let unopened = firstPlan[case: \.failure] == .disabled ? await session.isUnopenedMenuItem(target) : false
        switch firstPlan {
        case .success(let read):
            switch read.plan.opening {
            case let action?: opening = (action, false)
            case nil: return ReadyStep(planned: read, aimed: target)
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
        let ref: Int =
            switch await session.number(of: target) {
            case let ref?: ref
            case nil: throw .notOpen(nearest: nil)
            }
        let presented = try await session.presenting([ref], foreground: environment.policy.foreground, by: opening.action, keeping: keeping, validating: opening.validating, clock: environment.clock) {
            containers async throws(AutomationError) in
            (
                plan: try await session.plan(self, on: target, among: AutomationError.catching { try session.connection.windows() }, presented: opening.action != nil, policy: environment.policy),
                shown: containers.last?.ref
            )
        }
        let shown: Int? = keeping ? presented.value.shown : nil
        let planned = shown != nil && presented.activation == nil ? Planned(window: presented.value.plan.window, plan: .proven(.unchanged)) : presented.value.plan
        return ReadyStep(planned: planned, activation: presented.activation, openedContainer: shown, unrestored: presented.restored, aimed: target)
    }
}
