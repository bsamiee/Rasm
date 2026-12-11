internal import AppKit
internal import Applications
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Errors
internal import Foundation
internal import Imaging
internal import KeyLayout
internal import Processes
internal import Synchronization
internal import System
internal import Trust
internal import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [STEP_EXECUTION]

    struct StepRun: Sendable {
        let outcome: StepOutcome
        let generator: SystemRandomNumberGenerator
    }

    private enum PreparedStep {
        case completed(StepOutcome)
        case ready(ReadyStep)
    }

    struct ReadyStep {
        let planned: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt])
        let activation: ApplicationSession.ActivationState?
        let openedContainer: Int?
        let landing: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)?
        let resolution: StepOutcome.Resolved?
        let revealed: StepOutcome.Scrolled?
        let unrestored: DomainError<AutomationReason>?
        let aimed: Int?
    }

    func run(
        on session: ApplicationSession,
        clipboard: Int,
        environment: InputEnvironment,
        held: HeldContacts,
        generator initialGenerator: SystemRandomNumberGenerator,
        clock: some Clock<Duration> & Sendable,
        reaching: Bool = true,
    ) async throws(DomainError<AutomationReason>) -> StepRun {
        if reaching {
            let references: [Int] =
                switch action {
                    case .arrange, .set(clipboard, _): []
                    case .input(_, let path, .none, _, _, _, _, _): path.compactMap { target in target[case: \.element] }
                    default: action.ref.map { ref in [ref] } ?? []
                }
            let closedChecks: [Result<Int?, DomainError<AutomationReason>>] = await Array(
                references.async.map { ref async -> Result<Int?, DomainError<AutomationReason>> in
                    do throws(DomainError<AutomationReason>) {
                        try await session.perform(on: ref) { _ throws(DomainError<AutomationReason>) -> Void in }
                        return .success(nil)
                    } catch  where error.reason.is(\.notOpen) {
                        return .success(ref)
                    } catch {
                        return .failure(error)
                    }
                }
            )
            let closed: [Int] = try closedChecks.map { check throws(DomainError<AutomationReason>) in try check.get() }.compactMap(\.self)
            if !closed.isEmpty {
                let scoped = try await session.presenting(closed[...], clock: clock) { _ async throws(DomainError<AutomationReason>) in
                    try await run(on: session, clipboard: clipboard, environment: environment, held: held, generator: initialGenerator, clock: clock, reaching: false)
                }
                let updated = scoped.value.outcome.with { outcome in
                    outcome.activation = scoped.activation ?? outcome.activation
                    outcome.restored = outcome.restored ?? scoped.restored
                }
                return StepRun(outcome: updated, generator: scoped.value.generator)
            }
        }
        let process: pid_t = session.instance.process.pid
        let connection = session.connection
        let catalog = WindowCatalog(connection: connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        let changes = await session.messages()
        let placed: [Int: CGWindowID] = await session.placements()
        let scrolling = {
            @Sendable (
                mode: Scrolling
            ) async throws(DomainError<AutomationReason>) -> (
                window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?
            )? in
            guard case .input(.wheel(let by, let unit), let path, .none, _, _, _, _, _) = action, let target = path.first else { return nil }
            let allowed: Scrolling = unit == .pixel || mode != .writing ? mode : .reading
            return try await session.perform(on: target[case: \.element]) { element throws(DomainError<AutomationReason>) in
                try Self.scroll(element, at: target[case: \.point], of: process, by: by, scrolling: allowed, windowRecords: windowRecords, catalog: catalog, policy: environment.policy)
            }
        }
        let stepState: PreparedStep =
            switch action {
                case .arrange(let ref, let arrangement, let motion):
                    .completed(StepOutcome(proof: .value, frame: try await session.applyArrangement(arrangement, at: ref, motion: motion, policy: environment.policy)))
                case .set(clipboard, let value):
                    try writeClipboard(value)
                case .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _), .input(_, _, .some(let ref), _, _, _, _, _):
                    try await prepareTargetedStep(ref: ref, session: session, policy: environment.policy, clock: clock)
                case .input(let contact, let path, .none, let hold, let modifiers, let schedule, let edges, let windows):
                    try await prepareInputStep(
                        contact: contact,
                        path: path,
                        hold: hold,
                        modifiers: modifiers,
                        schedule: schedule,
                        edges: edges,
                        windows: windows,
                        process: process,
                        session: session,
                        windowRecords: windowRecords,
                        catalog: catalog,
                        policy: environment.policy,
                        scrolling: scrolling,
                    )
            }
        let prepared: ReadyStep
        switch stepState {
            case .completed(let outcome): return StepRun(outcome: outcome, generator: initialGenerator)
            case .ready(let ready): prepared = ready
        }
        let reading: @Sendable (NSAccessibility.Attribute) async throws(DomainError<AutomationReason>) -> AttributeValue.Scalar? = {
            [aimed = prepared.aimed] attribute async throws(DomainError<AutomationReason>) in
            try await session.perform(on: aimed) { element throws(DomainError<AutomationReason>) in try element?.value(attribute)?.scalar }
        }
        let owner: pid_t? = try prepared.planned.window.flatMap { number throws(DomainError<AutomationReason>) -> pid_t? in
            try InstanceState.Window.all(.optionIncludingWindow, catalog: catalog, relativeTo: number).first?.owner
        }
        let foreign: Bool = owner.map { owner in owner != process } == true
        let target = ApplicationSession.ActionTarget(window: foreign ? prepared.landing?.host ?? prepared.planned.window : prepared.planned.window, control: prepared.aimed, placed: placed)
        let pictured: Int? = await session.pictured(prepared.aimed, in: target.window)
        let confirmation = ConfirmationLoop(
            session: session,
            target: target,
            pictured: pictured,
            description: description,
            reading: reading,
            scrolling: scrolling,
            clock: clock,
        )
        return switch prepared.planned.plan {
            case .posting(let entry, let inputs, let readBack):
                try await RouteExecutor(
                    step: self,
                    prepared: prepared,
                    catalog: catalog,
                    windowRecords: windowRecords,
                    environment: environment,
                    held: held,
                    confirmation: confirmation,
                    foreign: foreign,
                ).run(entry: entry, inputs: inputs, readBack: readBack, generator: initialGenerator)
            case .proven, .answered, .opening:
                StepRun(outcome: try await confirmation.resolve(prepared, in: changes), generator: initialGenerator)
        }
    }

    private func writeClipboard(_ value: AttributeValue.Scalar) throws(DomainError<AutomationReason>) -> PreparedStep {
        guard let text = value.text else { throw DomainError<AutomationReason>(subject: "clipboard", reason: .invalidValue(value)) }
        try Pasteboard.write(text, to: .general)
        return .completed(StepOutcome(proof: .accepted))
    }

    private func prepareTargetedStep(
        ref: Int,
        session: ApplicationSession,
        policy: ActionPolicy,
        clock: some Clock<Duration> & Sendable,
    ) async throws(DomainError<AutomationReason>) -> PreparedStep {
        let pending: Result<(window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]), DomainError<AutomationReason>> = await Result { () async throws(DomainError<AutomationReason>) in
            try await session.plan(self, on: ref, presented: false, policy: policy)
        }
        let (through, opening): (Int?, NSAccessibility.Action?) =
            switch pending {
                case .success(let read): (read.plan[case: \.opening].map { _ in ref }, read.plan[case: \.opening])
                case .failure(let failure) where failure.reason.is(\.notOpen): (ref, nil)
                case .failure(let failure): throw failure
            }
        let keeping: Bool = if case .press = action { opening != nil } else { false }
        let presented = try await session.presenting(through, by: opening, keeping: keeping, clock: clock) {
            (containers: [Container]) async throws(DomainError<AutomationReason>) -> (plan: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]), shown: Int?) in
            switch (pending, opening) {
                case (.success(let read), .none): (read, nil)
                case (_, _): (try await session.plan(self, on: ref, presented: opening != nil, policy: policy), containers.last?.ref)
            }
        }
        let shownContainer = keeping ? presented.value.shown : nil
        let unchanged: Bool = shownContainer != nil && presented.activation == nil
        return .ready(
            ReadyStep(
                planned: unchanged ? (presented.value.plan.window, .proven(.unchanged), []) : presented.value.plan,
                activation: presented.activation,
                openedContainer: shownContainer,
                landing: nil,
                resolution: nil,
                revealed: nil,
                unrestored: presented.restored,
                aimed: action.ref,
            )
        )
    }

    private func prepareInputStep(
        contact: Input.Contact,
        path: [PointerTarget],
        hold: Duration,
        modifiers: Set<Modifier>,
        schedule: Input.Schedule,
        edges: Set<Input.Edge>,
        windows: [CGWindowID],
        process: pid_t,
        session: ApplicationSession,
        windowRecords: [WindowRecord],
        catalog: WindowCatalog,
        policy: ActionPolicy,
        scrolling:
            @Sendable (Scrolling) async throws(DomainError<AutomationReason>) -> (
                window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?
            )?,
    ) async throws(DomainError<AutomationReason>) -> PreparedStep {
        let scrolled: (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?)? = try await scrolling(
            from == nil || from == .accessibility ? .writing : .reading
        )
        if let proof = scrolled?.proof {
            if proof == .value, let window = scrolled?.host ?? scrolled?.window { await session.invalidate(window: window) }
            return .completed(StepOutcome(proof: proof, scrolled: scrolled?.scrolled))
        }
        let reachedChecks: [Result<(sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?), DomainError<AutomationReason>>] = await Array(
            path.async.map { target async in
                await Result { () async throws(DomainError<AutomationReason>) -> (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) in
                    switch target {
                        case .point(let sample): (sample, nil, [], nil)
                        case .element(let ref): try await session.perform(on: ref) { element throws(DomainError<AutomationReason>) in try Self.reach(element, at: ref, revealing: contact == .hover) }
                    }
                }
            }
        )
        let reachedSteps = try reachedChecks.map { check throws(DomainError<AutomationReason>) in try check.get() }
        let samples: [Input.Sample] = reachedSteps.map(\.sample)
        let numbers: [CGWindowID] = windows + reachedSteps.compactMap(\.window)
        let tried: [StepOutcome.Attempt] = (scrolled?.tried ?? []) + reachedSteps.flatMap(\.tried)
        let revealed: StepOutcome.Scrolled? = reachedSteps.compactMap(\.scrolled).last
        let landing: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? = try samples.first.flatMap { start throws(DomainError<AutomationReason>) in
            try Self.window(holding: start, of: process, among: numbers, windowRecords: windowRecords, catalog: catalog, policy: policy)
        }
        func findAimed(in hit: AXUIElement?) async throws(DomainError<AutomationReason>) -> Int? {
            guard let hit else { return nil }
            for link in hit.parentChain {
                let current = try DomainError<AutomationReason>.mapping(link.get())
                if let ref = await session.reference(of: current) { return ref }
            }
            return nil
        }
        let resolvedAimed = if let existing = action.ref { existing } else { try await findAimed(in: landing?.element) }
        let shown: CGWindowID? = landing?.number
        let keyed: Bool = contact.is(\.key) || contact.is(\.text) || contact == .modifiers
        let (focused, receiver): (CGWindowID?, pid_t?) =
            keyed
            ? try await session.perform(on: nil) { _ throws(DomainError<AutomationReason>) -> (CGWindowID?, pid_t?) in
                let application = AXUIElement.application(for: process)
                do throws(DomainError<AutomationReason>) {
                    return try (application.elements(.focusedWindow).first?.drawingWindowID, application.elements(.focusedUIElement).first?.actualProcess)
                } catch let failure where failure.reason.is(\.unanswered) || failure.reason.is(\.unansweredMayHaveRun) {
                    return (nil, nil)
                }
            }
            : (nil, nil)
        let window: CGWindowID? = scrolled?.window ?? shown ?? numbers.first ?? focused
        let input = Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)
        guard let route = keyed ? InputRoute.process(receiver: receiver) : window.map(InputRoute.window(number:)) else {
            throw DomainError<AutomationReason>(subject: description, reason: .absent)
        }
        let position: [Double] = scrolled?.position ?? []
        let readBack: ReadBack = position.isEmpty ? ReadBack(contact: contact, edges: edges) : .position(before: position)
        let served: Bool = landing.map { landing in landing.owner != process && landing.element != nil } == true
        let fronted: pid_t? = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess())
        let plain: Bool =
            (from == .accessibility || served && fronted != process) && contact == .button(.left) && samples.count == 1
            && edges == Self.everyEdge && schedule.count == 1 && modifiers.isEmpty && hold == .zero
        let pressing = { (start: AXUIElement) throws(DomainError<AutomationReason>) -> (element: AXUIElement, pressable: Bool, role: NSAccessibility.Role?)? in
            for link in start.parentChain {
                let current: AXUIElement = try DomainError<AutomationReason>.mapping(link.get())
                let role: NSAccessibility.Role? = current.role
                let offered: (answer: AXError, actions: [NSAccessibility.Action]) = current.actions()
                let pressable: Bool = try current.answered(offered.answer, offered.actions, reading: "actions")?.contains(.press) == true
                let stops: Bool =
                    switch role {
                        case .some(.row), .some(.window), .some(.application): true
                        case .some, .none: false
                    }
                if pressable || stops { return (current, pressable, role) }
            }
            return nil
        }
        let ended: (element: AXUIElement, pressable: Bool, role: NSAccessibility.Role?)? = try plain ? landing?.element.flatMap(pressing) : nil
        let meant: AXUIElement? = ended.flatMap { ended in ended.pressable || ended.role == .row ? ended.element : nil }
        let effect: StepOutcome.Resolved.Effect = ended?.pressable == false ? .selected : .pressed
        let named: Int? = if let meant { await session.reference(of: meant) } else { nil }
        let pressed: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt])? =
            if let meant, let named {
                try await ActionStep(action: .press(ref: named, action: .press), from: from).plan(
                    on: meant,
                    presented: false,
                    catalog: catalog,
                    connectionID: session.connection.sharedConnectionID,
                    policy: policy,
                    timeout: session.policy.messagingTimeout,
                    windowRecords: windowRecords,
                )
            } else {
                nil
            }
        let answered: Bool = pressed.map { pressed in pressed.plan.is(\.proven) || pressed.plan.is(\.answered) } == true
        let planResult: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt]) =
            if let pressed, !pressed.plan.is(\.opening) {
                (pressed.window ?? window, pressed.plan, tried + pressed.tried)
            } else {
                (window, .posting(route: route, inputs: [input], readBack: readBack), tried)
            }
        return .ready(
            ReadyStep(
                planned: planResult,
                activation: nil,
                openedContainer: nil,
                landing: landing,
                resolution: answered ? named.map { ref in StepOutcome.Resolved(ref: ref, effect: effect) } : nil,
                revealed: revealed,
                unrestored: nil,
                aimed: resolvedAimed,
            )
        )
    }
}
