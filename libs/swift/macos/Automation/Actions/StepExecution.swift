internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Errors
internal import Imaging
internal import KeyLayout
internal import Processes
internal import Synchronization
internal import System
internal import Trust
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    // --- [STEPS]

    struct ReadyStep {
        let planned: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt])
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var landing: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var unrestored: DomainError<AutomationReason>?
        var aimed: Int?
    }

    // --- [DELIVERY]

    struct Delivery: Sendable {
        let step: ActionStep
        let session: ApplicationSession
        let target: ApplicationSession.ActionTarget
        let pictured: Int?
        let foreign: Bool
        let catalog: WindowCatalog
        let windowRecords: [WindowRecord]
        let environment: InputEnvironment

        func outcome(of prepared: ReadyStep, amid changes: AsyncStream<ApplicationSession.Message>) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let confirmed: StepOutcome =
                switch prepared.planned.plan {
                case .posting(let entry, let inputs, let readBack): try await deliver(inputs, along: entry, readBack, prepared)
                case .proven(.accepted):
                    try await session.next(
                        { [activation = prepared.activation] change in
                            await session.evidence(of: change, target: target).map { _ in StepOutcome(proof: .change, activation: activation ?? change[case: \.prompting].flatMap(\.activation)) }
                        }, in: changes, clock: environment.clock) ?? StepOutcome(proof: .accepted)
                case .proven(let proof): StepOutcome(proof: proof)
                case .answered(let readBack): try await confirm(readBack, through: .accessibility, seeing: changes)
                case .opening: StepOutcome(proof: .change)
                }
            let reported =
                try await confirmed.route != nil && confirmed.proof == .value ? step.scrolled(.reporting, on: session, windowRecords: windowRecords, catalog: catalog, policy: environment.policy) : nil
            await session.invalidate(window: reported?.host ?? reported?.window)
            return StepOutcome(
                proof: confirmed.proof, route: confirmed.route, tried: prepared.planned.tried + confirmed.tried, activation: confirmed.activation ?? prepared.activation,
                scrolled: reported?.scrolled ?? prepared.revealed, resolved: prepared.resolution, evidence: confirmed.evidence, openedContainer: prepared.openedContainer,
                restored: confirmed.restored ?? prepared.unrestored)
        }

        private func deliver(_ inputs: [Input], along entry: InputRoute, _ readBack: ReadBack, _ prepared: ReadyStep) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let lifted = inputs.count == 1 && inputs[0].edges == [.up] ? environment.held.withLock { contacts in contacts[inputs[0].contact] } : nil
            let below = step.from.map { from in Set(InputRoute.Kind.allCases.prefix { kind in kind != from }) } ?? []
            let barred = foreign && InstanceState.Window.listed(in: catalog, where: \.statusBar).contains { bar in bar.number == prepared.planned.window }
            let landing = prepared.landing.map { landing in (number: landing.number, frame: landing.frame) }
            let routes =
                lifted.map { lifted in [lifted.route] } ?? entry.escalation(window: prepared.planned.window).filter { route in !below.contains(route.kind) && !(foreign && route.kind == .focused) }
            let retryable: [PartialCaseKeyPath<AutomationReason>] = [\.refused, \.absent, \.noChangeSeen, \.systemShortcut, \.frontElsewhere, \.keyFocusElsewhere, \.covered, \.windowServer]
            let start: (failed: [StepOutcome.Attempt], reached: Result<StepOutcome, DomainError<AutomationReason>>?) = ([], nil)
            let delivery = await routes.prefix(inputs.allSatisfy { input in input.edges == ActionStep.everyEdge } ? routes.count : 1).async.reduce(start) { state, route in
                switch state.reached {
                case _?: state
                case nil:
                    switch await Result(catching: { () async throws(DomainError<AutomationReason>) in
                        try await attempt(route, inputs, readBack, landing: landing, clickState: lifted?.clickState ?? 1, barred: barred, after: state.failed)
                    }) {
                    case .failure(let failure) where retryable.contains(where: { path in failure.reason.is(path) }): (state.failed + [StepOutcome.Attempt(route: route.kind, failure: failure)], nil)
                    case let reached: (state.failed, reached)
                    }
                }
            }
            return switch delivery.reached {
            case let reached?: try reached.get()
            case nil: throw .init(subject: step.description, reason: .undelivered(routes: delivery.failed.keyed(by: \.route).mapValues(\.failure.reason)))
            }
        }

        private func attempt(
            _ route: InputRoute, _ inputs: [Input], _ readBack: ReadBack, landing: (number: CGWindowID, frame: CGRect?)?, clickState: Int64, barred: Bool, after failed: [StepOutcome.Attempt]
        ) async throws(DomainError<AutomationReason>) -> StepOutcome {
            var generator = SystemRandomNumberGenerator()
            let process = session.instance.process.pid
            let pressing = inputs.contains { input in input.contact.is(\.button) }
            let pointed = pressing ? inputs.first?.path.first : nil
            let under = try pointed.flatMap { pointed throws(DomainError<AutomationReason>) in
                try landing.flatMap { landing throws(DomainError<AutomationReason>) in
                    try ActionStep.window(holding: pointed, of: process, among: [landing.number], windowRecords: windowRecords, catalog: catalog, policy: environment.policy)
                }
            }
            let corners = { (frame: CGRect?) -> [Double] in frame.map { frame in [frame.minX, frame.minY, frame.maxX, frame.maxY] } ?? [] }
            let timeline =
                switch (pointed, landing) {
                case (_?, let landing?)
                where under?.number != landing.number || !corners(landing.frame).elementsEqual(corners(under?.frame), by: { start, end in abs(start - end) <= environment.policy.landingTolerance }):
                    throw DomainError<AutomationReason>(subject: "target under pointer", reason: .notOpen(nearest: []))
                case (_, _): try environment.timeline(for: inputs, clickState: clickState, using: &generator)
                }
            let fronted = try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }
            let (drawing, summoning, refusal): (Int?, Bool, DomainError<AutomationReason>?) =
                switch readBack {
                case .change:
                    (
                        barred ? nil : pictured, barred,
                        route.kind == .window && !foreign && pressing && fronted != process ? DomainError<AutomationReason>(subject: "\(route.kind)", reason: .noChangeSeen) : nil
                    )
                case .posting, .value, .position: (nil, false, nil)
                }
            let posting = { () async throws(DomainError<AutomationReason>) -> StepOutcome in
                let (stills, missed): ((first: CGImage, second: CGImage)?, [StepOutcome.Attempt]) =
                    switch drawing {
                    case let drawing?:
                        switch await Result(catching: { () async throws(DomainError<AutomationReason>) in (try await session.still(drawing), try await session.still(drawing)) }) {
                        case .success(let stills): (stills, [])
                        case .failure(let failure): (nil, [StepOutcome.Attempt(route: route.kind, failure: failure)])
                        }
                    case nil: (nil, [])
                    }
                let seen = await session.messages()
                let processed = await session.processed()
                let posted = try await route.post(
                    timeline.events, for: process, connection: session.connection, timeout: session.policy.messagingTimeout,
                    matching: { proving async throws(DomainError<AutomationReason>) in
                        try await confirm(readBack, through: route.kind, seeing: seen, processed: processed, stills: stills, refusing: refusal, proving: proving)
                    },
                    onPosted: { [partials = timeline.partials] in
                        environment.held.withLock { contacts in
                            partials.forEach { input, edge, clicks in
                                contacts[input.contact] =
                                    switch edge {
                                    case .down: HeldContact(clickState: clicks, route: route, path: Array(input.path.suffix(1)))
                                    case .up: contacts[input.contact].flatMap { kept in kept.route == route ? nil : kept }
                                    }
                            }
                        }
                    })
                return StepOutcome(proof: posted.proof.proof, route: route, tried: failed + missed + posted.proof.tried, evidence: posted.proof.evidence, restored: posted.restored)
            }
            let summoned = { () async throws(DomainError<AutomationReason>) -> StepOutcome in
                let hosted = { () throws(DomainError<AutomationReason>) -> Set<CGWindowID> in
                    let rows = InstanceState.Window.listed(in: catalog, where: \.onScreen)
                    let served = try Set(
                        rows.map(\.owner).uniqued().filter { owner throws(DomainError<AutomationReason>) in
                            try owner == process
                                ? true : DomainError<AutomationReason>.catching(subject: "responsible process of \(owner)") { try ProcessResponsibility.responsible(for: owner) == process }
                        })
                    return Set(rows.lazy.filter { row in served.contains(row.owner) }.map(\.number))
                }
                let listed = try hosted()
                try await session.foregroundGrant.permit(process).get()
                let fronts: AsyncStream<ApplicationSession.Message>? = await fronted == process ? session.messages() : nil
                let posted = try await posting()
                let shown = try hosted()
                let lowered: Bool? =
                    switch shown.isStrictSubset(of: listed) ? fronts : nil {
                    case let fronts?: try await session.next({ change in change[case: \.frontmost] == false ? false : nil }, in: fronts, clock: environment.clock)
                    case nil: nil
                    }
                let raised =
                    switch lowered {
                    case let active?: active
                    case nil: try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() } == process
                    }
                let activation: ApplicationSession.ActivationState? =
                    switch (shown == listed, raised, fronts) {
                    case (false, true, _): .foreground
                    case (false, false, _?): .restored(back: true)
                    case (true, _, _), (false, false, nil): nil
                    }
                return StepOutcome(proof: shown == listed ? posted.proof : .change, route: route, tried: posted.tried, activation: activation, evidence: posted.evidence, restored: posted.restored)
            }
            return try await summoning ? summoned() : posting()
        }

        private func confirm(
            _ readBack: ReadBack, through kind: InputRoute.Kind, seeing events: AsyncStream<ApplicationSession.Message>,
            processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)? = nil, stills: (first: CGImage, second: CGImage)? = nil,
            refusing refusal: DomainError<AutomationReason>? = nil, proving: (userData: ClosedRange<Int64>, stateID: Int64)? = nil
        ) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let clock = environment.clock
            let deadline = clock.now.advanced(by: session.policy.messagingTimeout)
            let delivered = try await session.delivered(proving, in: processed?.reports, clock: clock)
            let idles = processed.flatMap { processed in delivered && processed.idling ? processed.reports : nil }
            let undrawn: StepOutcome.Proof =
                switch (kind, delivered) {
                case (.accessibility, _): .accepted
                case (_, true): .delivered
                case (_, false): .posted
                }
            switch readBack {
            case .posting: return StepOutcome(proof: undrawn)
            case .change:
                let heard: @Sendable (InstanceEvent.Change) async -> StepOutcome.Evidence? = { change in await session.evidence(of: change, target: target) }
                let found: StepOutcome.Evidence? =
                    switch (pictured, stills, idles) {
                    case let (pictured?, stills?, idles?):
                        try await Task.race(
                            { () async throws(DomainError<AutomationReason>) in try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline)) },
                            until: { () async -> Result<StepOutcome.Evidence?, DomainError<AutomationReason>>? in
                                switch await Result(catching: { () async throws(DomainError<AutomationReason>) in
                                    try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline)) ? drawn(pictured, after: stills) : nil
                                }) {
                                case .success(let evidence?): .success(evidence)
                                case .success(nil), .failure: nil
                                }
                            })
                    case (_, _, _): try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline))
                    }
                let redrawn: Result<StepOutcome.Evidence?, DomainError<AutomationReason>>? =
                    switch (found, pictured, stills) {
                    case (nil, let pictured?, let stills?): await Result(catching: { () async throws(DomainError<AutomationReason>) in try await drawn(pictured, after: stills) })
                    case (_, _, _): nil
                    }
                return switch (found ?? redrawn?[case: \.success].flatMap(\.self), redrawn?[case: \.failure], refusal) {
                case (let evidence?, _, _): StepOutcome(proof: .change, evidence: evidence)
                case (nil, _, let refusal?): throw refusal
                case (nil, let failure?, nil): StepOutcome(proof: undrawn, tried: [StepOutcome.Attempt(route: kind, failure: failure)])
                case (nil, nil, nil): StepOutcome(proof: undrawn)
                }
            case .value(let attribute, let before, let after, let masked):
                let read = { @Sendable () async throws(DomainError<AutomationReason>) -> AttributeValue.Scalar? in
                    try await session.perform(on: target.control) { element throws(DomainError<AutomationReason>) in try element?.value(attribute)?.scalar }
                }
                let idled = try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                let first = try await read()
                let awaited: Result<AttributeValue.Scalar?, DomainError<AutomationReason>>? =
                    try await idled || first?.states(after, masked: masked) == true
                    ? .success(first)
                    : session.next(
                        { (change: InstanceEvent.Change) async -> Result<AttributeValue.Scalar?, DomainError<AutomationReason>>? in
                            switch await session.evidence(of: change, target: target) {
                            case _?:
                                switch await Result(catching: read) {
                                case .success(let value) where value?.states(after, masked: masked) != true: nil
                                case let settled: settled
                                }
                            case nil: nil
                            }
                        }, in: events, clock: clock, within: clock.now.duration(to: deadline))
                let value: AttributeValue.Scalar? =
                    switch awaited {
                    case let awaited?: try awaited.get()
                    case nil: try await read()
                    }
                return switch (value?.states(after, masked: masked) == true, value == before) {
                case (true, _): StepOutcome(proof: .value)
                case (false, true): StepOutcome(proof: undrawn)
                case (false, false): throw .init(subject: "\(attribute.rawValue) after \(step.description)", reason: .readBack(value))
                }
            case .position(let before):
                let reached: [Double]? = try await Task.withTimeout(session.policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> [Double] in
                    let values = session.notices(of: .valueChanged)
                    let position = { @Sendable () async throws(DomainError<AutomationReason>) -> [Double] in
                        try await step.scrolled(.reading, on: session, windowRecords: windowRecords, catalog: catalog, policy: environment.policy)?.position ?? before
                    }
                    let first = try await position()
                    let idled = try await first == before ? session.drained(idles, clock: clock, within: session.policy.messagingTimeout) : false
                    let settled = try await idled ? position() : first
                    return try await settled == before ? values.map { _ in await Result(catching: position) }.first { moved in moved[case: \.success] != before }?.get() ?? before : settled
                }
                let after = reached ?? before
                return StepOutcome(proof: after != before && after.count == before.count ? .value : undrawn)
            }
        }

        private func drawn(_ pictured: Int, after stills: (first: CGImage, second: CGImage)) async throws(DomainError<AutomationReason>) -> StepOutcome.Evidence? {
            let image = try await session.still(pictured)
            return try DomainError<AutomationReason>.catching { try image.drew(after: stills.first, stills.second) } ? StepOutcome.Evidence(ref: pictured, change: .drawn) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [STEP_EXECUTION]

    func run(on session: ApplicationSession, clipboard: Int, environment: InputEnvironment) async throws(DomainError<AutomationReason>) -> StepOutcome {
        switch action {
        case .arrange(let ref, let arrangement, let motion): try await StepOutcome(proof: .value, frame: session.applyArrangement(arrangement, at: ref, motion: motion, policy: environment.policy))
        case .set(clipboard, let value):
            switch try value.text.map({ text throws(DomainError<AutomationReason>) in try Pasteboard.write(text, to: .general) }) {
            case .some: StepOutcome(proof: .accepted)
            case .none: throw .init(subject: "clipboard", reason: .invalidValue(value))
            }
        case .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _), .input(_, _, .some(let ref), _, _, _, _, _):
            try await reaching([ref], on: session, environment: environment)
        case .input(_, let path, .none, _, _, _, _, _): try await reaching(path.compactMap { target in target[case: \.element] }, on: session, environment: environment)
        }
    }

    private func reaching(_ refs: [Int], on session: ApplicationSession, environment: InputEnvironment) async throws(DomainError<AutomationReason>) -> StepOutcome {
        let closed = try await Array(
            refs.async.map { ref async -> Result<Int?, DomainError<AutomationReason>> in
                switch await (Result { () async throws(DomainError<AutomationReason>) in try await session.perform(on: ref) { _ throws(DomainError<AutomationReason>) in } }) {
                case .success: .success(nil)
                case .failure(let failure) where failure.reason.is(\.notOpen): .success(ref)
                case .failure(let failure): .failure(failure)
                }
            }
        ).map { closed throws(DomainError<AutomationReason>) in try closed.get() }.compactMap(\.self)
        let attempt = { () async throws(DomainError<AutomationReason>) in try await execute(on: session, environment: environment) }
        let scoped =
            try await closed.isEmpty
            ? (value: attempt(), activation: nil, restored: nil) : session.presenting(closed, clock: environment.clock) { _ async throws(DomainError<AutomationReason>) in try await attempt() }
        return scoped.value.with { outcome in
            outcome.activation = scoped.activation ?? outcome.activation
            outcome.restored = outcome.restored ?? scoped.restored
        }
    }

    private func execute(on session: ApplicationSession, environment: InputEnvironment) async throws(DomainError<AutomationReason>) -> StepOutcome {
        let process = session.instance.process.pid
        let catalog = WindowCatalog(connection: session.connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        let changes = await session.messages()
        let placed = await session.placements()
        let scrolled = try await self.scrolled(
            (from ?? .accessibility) == .accessibility ? .writing : .reading, on: session, windowRecords: windowRecords, catalog: catalog, policy: environment.policy)
        await session.invalidate(window: scrolled?.proof == .value ? scrolled?.host ?? scrolled?.window : nil)
        let prepared: ReadyStep =
            switch (action, scrolled) {
            case (_, .some((_, _, _, let proof?, let report))): ReadyStep(planned: (nil, .proven(proof), []), revealed: report)
            case (.press(let ref, _), _), (.set(let ref, _), _), (.select(let ref, _), _), (.replace(let ref, _, _), _), (.input(_, _, .some(let ref), _, _, _, _, _), _):
                try await targeting(ref, on: session, environment: environment)
            case (.input(let contact, let path, .none, let hold, let modifiers, let schedule, let edges, let windows), let scrolled):
                try await pointing(
                    contact, along: path, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges, windows: windows, after: (scrolled?.window, scrolled?.position ?? []), on: session,
                    windowRecords: windowRecords, catalog: catalog, policy: environment.policy)
            case (.arrange, _): throw .init(subject: description, reason: .refused)
            }
        let owner = prepared.planned.window.flatMap { number in InstanceState.Window.described(number, in: catalog)?.owner }
        let foreign = owner.map { owner in owner != process } ?? false
        let target = ApplicationSession.ActionTarget(window: (foreign ? prepared.landing?.host : nil) ?? prepared.planned.window, control: prepared.aimed, placed: placed)
        return try await Delivery(
            step: self, session: session, target: target, pictured: session.pictured(prepared.aimed, in: target.window), foreign: foreign, catalog: catalog, windowRecords: windowRecords,
            environment: environment
        ).outcome(of: prepared, amid: changes)
    }

    private func targeting(_ ref: Int, on session: ApplicationSession, environment: InputEnvironment) async throws(DomainError<AutomationReason>) -> ReadyStep {
        let pending = await Result { () async throws(DomainError<AutomationReason>) in try await session.plan(self, on: ref, presented: false, policy: environment.policy) }
        let (through, opening): ([Int], NSAccessibility.Action?) =
            switch pending {
            case .success(let read): (read.plan[case: \.opening].map { _ in [ref] } ?? [], read.plan[case: \.opening])
            case .failure(let failure) where failure.reason.is(\.notOpen): ([ref], nil)
            case .failure(let failure): throw failure
            }
        let keeping =
            switch action {
            case .press: opening != nil
            case .arrange, .set, .select, .replace, .input: false
            }
        let presented = try await session.presenting(through, by: opening, keeping: keeping, clock: environment.clock) { containers async throws(DomainError<AutomationReason>) in
            switch (pending, opening) {
            case (.success(let read), nil): (plan: read, shown: Int?.none)
            case (.success, _?), (.failure, _): (plan: try await session.plan(self, on: ref, presented: opening != nil, policy: environment.policy), shown: containers.last?.ref)
            }
        }
        let shown = keeping ? presented.value.shown : nil
        return ReadyStep(
            planned: shown != nil && presented.activation == nil ? (presented.value.plan.window, .proven(.unchanged), []) : presented.value.plan, activation: presented.activation,
            openedContainer: shown, unrestored: presented.restored, aimed: ref)
    }

    private func pointing(
        _ contact: Input.Contact, along path: [PointerTarget], hold: Duration, modifiers: Set<Modifier>, schedule: Input.Schedule, edges: Set<Input.Edge>, windows: [CGWindowID],
        after scrolled: (window: CGWindowID?, position: [Double]), on session: ApplicationSession, windowRecords: [WindowRecord], catalog: WindowCatalog, policy: ActionPolicy
    ) async throws(DomainError<AutomationReason>) -> ReadyStep {
        let process = session.instance.process.pid
        let reached = try await Array(
            path.async.map { target in
                await Result { () async throws(DomainError<AutomationReason>) in
                    switch target {
                    case .point(let sample): (sample: sample, window: CGWindowID?.none, tried: [StepOutcome.Attempt](), scrolled: StepOutcome.Scrolled?.none)
                    case .element(let ref): try await session.perform(on: ref) { element throws(DomainError<AutomationReason>) in try Self.reach(element, at: ref, revealing: contact == .hover) }
                    }
                }
            }
        ).map { reached throws(DomainError<AutomationReason>) in try reached.get() }
        let samples = reached.map(\.sample)
        let numbers = windows + reached.compactMap(\.window)
        let landing = try samples.first.flatMap { start throws(DomainError<AutomationReason>) in
            try Self.window(holding: start, of: process, among: numbers, windowRecords: windowRecords, catalog: catalog, policy: policy)
        }
        let aimed: Int? =
            switch action.ref {
            case let ref?: ref
            case nil:
                try await landing?.element?.parentChain.async.map { link in
                    await Result { () async throws(DomainError<AutomationReason>) in try await session.reference(of: DomainError<AutomationReason>.catching { try link.get() }) }
                }.first { found in found != .success(nil) }?.get()
            }
        let focus: (window: CGWindowID?, receiver: pid_t?)? =
            switch contact {
            case .key, .text, .modifiers:
                switch Result(catching: { () throws(DomainError<AutomationReason>) in
                    let application = AXUIElementCreateApplication(process)
                    return try (application.elements(.focusedWindow).first?.drawingWindowID, application.elements(.focusedUIElement).first?.actualProcess)
                }) {
                case .success(let focus): focus
                case .failure(let failure) where failure.reason.is(\.unanswered) || failure.reason.is(\.unansweredMayHaveRun): (nil, nil)
                case .failure(let failure): throw failure
                }
            case .button, .hover, .wheel: nil
            }
        let window = scrolled.window ?? landing?.number ?? numbers.first ?? focus?.window
        let route = focus.map { focus in InputRoute.process(receiver: focus.receiver) } ?? window.map(InputRoute.window(number:))
        let fronted = try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }
        let served = landing.map { landing in landing.owner != process && landing.element != nil } ?? false
        let plain =
            (from == .accessibility || served && fronted != process) && contact == .button(.left) && samples.count == 1 && edges == Self.everyEdge && schedule.count == 1 && modifiers.isEmpty
            && hold == .zero
        let meant = try (plain ? landing?.element : nil).flatMap { start throws(DomainError<AutomationReason>) in
            try Self.nearest(along: start.parentChain) { ancestor throws(DomainError<AutomationReason>) -> (element: AXUIElement, effect: StepOutcome.Resolved.Effect)?? in
                switch (try ancestor.offers(.press), ancestor.role) {
                case (true, _): .some((ancestor, .pressed))
                case (false, .some(.row)): .some((ancestor, .selected))
                case (false, .some(.window)), (false, .some(.application)): .some(nil)
                case (false, _): nil
                }
            }
        }.flatMap(\.self)
        let named: Int? =
            switch meant {
            case let meant?: await session.reference(of: meant.element)
            case nil: nil
            }
        let pressed: (window: CGWindowID?, plan: ExecutionPlan, tried: [StepOutcome.Attempt])? =
            switch (meant, named) {
            case let (meant?, named?): try await ActionStep(action: .press(ref: named, action: .press), from: from).plan(on: meant.element, in: session, presented: false, policy: policy)
            case (nil, _), (_, nil): nil
            }
        let resolution: StepOutcome.Resolved? =
            switch pressed?.plan {
            case .proven, .answered: meant.flatMap { meant in named.map { ref in StepOutcome.Resolved(ref: ref, effect: meant.effect) } }
            case .posting, .opening, nil: nil
            }
        let tried = reached.flatMap(\.tried)
        let planned =
            switch (pressed, route) {
            case let (pressed?, _) where !pressed.plan.is(\.opening): (pressed.window ?? window, pressed.plan, tried + pressed.tried)
            case (_, let route?):
                (
                    window,
                    ExecutionPlan.posting(
                        route: route, inputs: [Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)],
                        readBack: scrolled.position.isEmpty ? ReadBack(contact: contact, edges: edges) : .position(before: scrolled.position)), tried
                )
            case (_, nil): throw DomainError<AutomationReason>(subject: description, reason: .absent)
            }
        return ReadyStep(planned: planned, landing: landing, resolution: resolution, revealed: reached.compactMap(\.scrolled).last, aimed: aimed)
    }
}
