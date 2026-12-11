internal import AppKit
internal import Applications
internal import CasePathsCore
internal import CoreGraphics
internal import Errors
internal import Processes
internal import Synchronization
internal import System
internal import Trust
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    // --- [ROUTES]

    struct RouteExecutor<ClockType: Clock & Sendable> where ClockType.Duration == Duration {
        let step: ActionStep
        let prepared: ReadyStep
        let catalog: WindowCatalog
        let windowRecords: [WindowRecord]
        let environment: InputEnvironment
        let held: HeldContacts
        let confirmation: ConfirmationLoop<ClockType>
        let foreign: Bool

        private var session: ApplicationSession { confirmation.session }
        private var process: pid_t { session.instance.process.pid }

        private func hosted() throws(DomainError<AutomationReason>) -> Set<CGWindowID> {
            let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, catalog: catalog)
            let served: [InstanceState.Window] = try rows.filter { (row: InstanceState.Window) throws(DomainError<AutomationReason>) -> Bool in
                guard row.owner != process else { return true }
                do throws(Errno) {
                    return try ProcessResponsibility.responsible(for: row.owner) == process
                } catch {
                    throw DomainError<AutomationReason>(subject: "responsible process of \(row.owner)", reason: .system(error))
                }
            }
            return Set(served.map(\.number))
        }
        func run(
            entry: InputRoute,
            inputs: [Input],
            readBack: ReadBack,
            generator initialGenerator: SystemRandomNumberGenerator,
        ) async throws(DomainError<AutomationReason>) -> StepRun {
            var generator = initialGenerator
            let lifted: HeldContact? = inputs.count == 1 && inputs[0].edges == [.up] ? held.state.withLock { $0[inputs[0].contact] } : nil
            let below: Set<InputRoute.Kind> = Set(InputRoute.Kind.allCases.prefix { kind in kind != step.from && step.from != nil })
            let bars: [InstanceState.Window] = if foreign { try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll, catalog: catalog)) } else { [] }
            let barred: Bool = prepared.planned.window.map { number in bars.contains { bar in bar.number == number } } == true
            let routes: [InputRoute] =
                lifted.map { lifted in [lifted.route] }
                ?? ([entry] + entry.fallbacks(window: prepared.planned.window)).filter { route in !below.contains(route.kind) && !(foreign && route.kind == .focused) }
            let partial: Bool = inputs.contains { input in input.edges != ActionStep.everyEdge }
            let (drawing, summoning): (Int?, Bool) =
                switch readBack {
                    case .change: (barred ? nil : confirmation.pictured, barred)
                    case .posting, .value, .position: (nil, false)
                }
            let values: AsyncStream<Void>? = if case .position = readBack { session.notices(of: .valueChanged) } else { nil }
            let pressing: Bool = inputs.contains { input in input.contact.is(\.button) }
            let retryableReasons: [PartialCaseKeyPath<AutomationReason>] = [\.refused, \.absent, \.noChangeSeen, \.systemShortcut, \.frontElsewhere, \.keyFocusElsewhere, \.covered, \.windowServer]
            let selected = partial ? Array(routes.prefix(1)) : routes
            var tried = prepared.planned.tried
            var undelivered: [InputRoute.Kind: AutomationReason] = [:]
            for route in selected {
                let attempted = await Result {
                    () async throws(DomainError<AutomationReason>) in
                    try await attempt(
                        route,
                        inputs: inputs,
                        readBack: readBack,
                        lifted: lifted,
                        drawing: drawing,
                        summoning: summoning,
                        pressing: pressing,
                        values: values,
                        generator: &generator,
                    )
                }
                switch attempted {
                    case .success(let reached):
                        let wheeled: Bool = if case .input(.wheel, _, .none, _, _, _, _, _) = step.action { true } else { false }
                        let reported: (window: CGWindowID?, host: CGWindowID?, position: [Double], proof: StepOutcome.Proof?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?)? =
                            try await wheeled && reached.proof == .value ? confirmation.scrolling(.reporting) : nil
                        let outcome = StepOutcome(
                            proof: reached.proof,
                            route: route,
                            tried: tried + reached.notes,
                            activation: reached.activation,
                            scrolled: reported?.scrolled ?? prepared.revealed,
                            resolved: prepared.resolution,
                            evidence: reached.evidence,
                            openedContainer: prepared.openedContainer,
                            restored: reached.restored ?? prepared.unrestored,
                        )
                        if let window = reported?.host ?? reported?.window { await session.invalidate(window: window) }
                        return StepRun(outcome: outcome, generator: generator)
                    case .failure(let error) where retryableReasons.contains(where: { path in error.reason.is(path) }):
                        tried.append(StepOutcome.Attempt(route: route.kind, failure: error))
                        undelivered[route.kind] = error.reason
                    case .failure(let error):
                        throw error
                }
            }
            throw DomainError<AutomationReason>(subject: step.description, reason: .undelivered(routes: undelivered))
        }

        private func attempt(
            _ route: InputRoute,
            inputs: [Input],
            readBack: ReadBack,
            lifted: HeldContact?,
            drawing: Int?,
            summoning: Bool,
            pressing: Bool,
            values: AsyncStream<Void>?,
            generator: inout SystemRandomNumberGenerator,
        ) async throws(DomainError<AutomationReason>) -> (
            proof: StepOutcome.Proof, restored: DomainError<AutomationReason>?, notes: [StepOutcome.Attempt],
            evidence: StepOutcome.Evidence?, activation: ApplicationSession.ActivationState?
        ) {
            let combined = try environment.timeline(for: inputs, clickState: lifted?.clickState ?? 1, using: &generator)
            let listed: Set<CGWindowID> = try hosted()
            let fronted: pid_t? = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess())
            let ahead: Bool = summoning && fronted == process
            if summoning { try await session.foregroundGrant.permit(process).get() }
            let fronts: AsyncStream<ApplicationSession.Message>? =
                if ahead { await session.messages() } else { nil }
            let pointed: Input.Sample? = pressing ? inputs.first?.path.first : nil
            let under: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? = try pointed.flatMap {
                pointed throws(DomainError<AutomationReason>) -> (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? in
                try prepared.landing.flatMap { landing throws(DomainError<AutomationReason>) -> (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)? in
                    try ActionStep.window(holding: pointed, of: process, among: [landing.number], windowRecords: windowRecords, catalog: catalog, policy: environment.policy)
                }
            }
            let corners = { (frame: CGRect?) -> [Double] in frame.map { frame in [frame.minX, frame.minY, frame.maxX, frame.maxY] } ?? [] }
            let landed: [Double] = corners(prepared.landing?.frame)
            let found: [Double] = corners(under?.frame)
            let unmoved: Bool = landed.count == found.count && zip(landed, found).allSatisfy { start, end in abs(start - end) <= environment.policy.landingTolerance }
            guard prepared.landing == nil || pointed == nil || under?.number == prepared.landing?.number && unmoved else {
                throw DomainError<AutomationReason>(subject: "target under pointer", reason: .notOpen(nearest: []))
            }
            let captured: Result<(first: CGImage, second: CGImage), DomainError<AutomationReason>>? =
                if let drawing {
                    await Result { () async throws(DomainError<AutomationReason>) in (try await session.still(drawing), try await session.still(drawing)) }
                } else {
                    nil
                }
            let (stills, missed): ((first: CGImage, second: CGImage)?, StepOutcome.Attempt?) =
                switch captured {
                    case .success(let held): (held, nil)
                    case .failure(let failure): (nil, StepOutcome.Attempt(route: route.kind, failure: failure))
                    case .none: (nil, nil)
                }
            let fallback: Bool = route.kind == .window && !foreign && pressing && fronted != process
            let seen = await session.messages()
            let processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)? = await session.processed()
            let updates: [(Input.Contact, HeldContact?)] = combined.partials.map { input, edge, indices in
                switch edge {
                    case .down:
                        let clickState: Int64 =
                            if input.contact.is(\.button), let first = indices.first {
                                combined.events[first].event.getIntegerValueField(.mouseEventClickState)
                            } else {
                                1
                            }
                        return (input.contact, HeldContact(clickState: clickState, route: route, path: Array(input.path.suffix(1))))
                    case .up:
                        return (input.contact, nil)
                }
            }
            let held = self.held
            let confirmation = self.confirmation
            let onPosted: @Sendable () -> Void = {
                guard !updates.isEmpty else { return }
                held.state.withLock { contacts in
                    for (contact, hold) in updates where hold != nil || contacts[contact]?.route == route {
                        contacts[contact] = hold
                    }
                }
            }
            let posted = try await route.post(
                combined.events,
                for: process,
                connection: session.connection,
                timeout: session.policy.messagingTimeout,
                cursorRestore: true,
                matching: { proving async throws(DomainError<AutomationReason>) in
                    try await confirmation.confirm(readBack, seen, route.kind, values, stills, fallback, processed, proving)
                },
                onPosted: onPosted,
            )
            let notes: [StepOutcome.Attempt] = [missed, posted.proof.note].compactMap(\.self)
            guard summoning else { return (posted.proof.proof, posted.restored, notes, posted.proof.evidence, prepared.activation) }
            let shown: Set<CGWindowID> = try hosted()
            if let fronts, shown.isStrictSubset(of: listed) {
                _ = try await session.next({ change in change[case: \.frontmost] == false ? () : nil }, in: fronts, clock: confirmation.clock)
            }
            let raised: Bool = try DomainError<AutomationReason>.mapping(ProcessSerial.frontProcess()) == process
            let activation: ApplicationSession.ActivationState? =
                switch (shown == listed, raised, ahead) {
                    case (false, true, _): .foreground
                    case (false, false, true): .restored(back: true)
                    case (_, _, _): prepared.activation
                }
            return (shown == listed ? posted.proof.proof : .change, posted.restored, notes, nil, activation)
        }
    }
}
