internal import Algorithms
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Rendering
internal import Desktop
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    // --- [STEPS]

    private struct ReadyStep {
        let planned: Planned
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var landing: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect?)?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var unrestored: DomainError<AutomationReason>?
        var aimed: Int?
    }

    // --- [DELIVERY]

    private struct Delivery<Timing: Clock<Duration>>: Sendable {
        let step: ActionStep
        let session: ApplicationSession
        let target: ApplicationSession.ActionTarget
        let pictured: Int?
        let foreign: Bool
        let windowRecords: [WindowRecord]
        let environment: InputEnvironment<Timing>

        func outcome(of prepared: ReadyStep, amid changes: AsyncStream<ApplicationSession.Message>) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let confirmed: StepOutcome =
                switch prepared.planned.plan {
                case .posting(let entry, let inputs, let readBack): try await deliver(inputs, along: entry, readBack, prepared)
                case .proven(.accepted):
                    switch await Result(catching: { () async throws(DomainError<AutomationReason>) in
                        try await session.next(
                            { [activation = prepared.activation] change in
                                await session.evidence(of: change, target: target).map { evidence in
                                    StepOutcome(proof: .change, activation: activation ?? change[case: \.prompting].flatMap(\.activation), evidence: evidence)
                                }
                            }, in: changes, clock: environment.clock)
                    }) {
                    case .success(let observed): observed ?? StepOutcome(proof: .accepted)
                    case .failure(let failure): StepOutcome(proof: failure.reason == .system(.noSuchProcess) ? .exit : .accepted, tried: [StepOutcome.Attempt(route: .accessibility, failure: failure)])
                    }
                case .proven(let proof): StepOutcome(proof: proof)
                case .answered(let readBack):
                    switch await Result(catching: { () async throws(DomainError<AutomationReason>) in try await confirm(readBack, through: .accessibility, seeing: changes) }) {
                    case .success(let observed): observed
                    case .failure(let failure):
                        StepOutcome(proof: failure.reason == .system(.noSuchProcess) ? .exit : .unanswered, tried: [StepOutcome.Attempt(route: .accessibility, failure: failure)])
                    }
                case .opening: StepOutcome(proof: .change)
                }
            let (affected, scrolled, attempts): (CGWindowID?, StepOutcome.Scrolled?, [StepOutcome.Attempt]) =
                switch await Result(catching: { () async throws(DomainError<AutomationReason>) in
                    try await confirmed.route != nil && confirmed.proof == .value ? step.scrolled(.reporting, on: session, windowRecords: windowRecords, policy: environment.policy) : nil
                }) {
                case .success(let report): (report?.host ?? report?.window, report?.scrolled, [])
                case .failure(let failure): (nil, nil, [StepOutcome.Attempt(route: confirmed.route?.kind ?? .accessibility, failure: failure)])
                }
            await session.invalidate(window: affected)
            return StepOutcome(
                proof: confirmed.proof, frame: prepared.planned.frame, route: confirmed.route, inputDelivery: confirmed.inputDelivery,
                tried: prepared.planned.tried + confirmed.tried + attempts, activation: confirmed.activation ?? prepared.activation,
                scrolled: scrolled ?? prepared.revealed, resolved: prepared.resolution, evidence: confirmed.evidence, openedContainer: prepared.openedContainer,
                restored: DomainError<AutomationReason>.joined([confirmed.restored, prepared.unrestored], subject: step.description))
        }

        private func deliver(_ inputs: [Input], along entry: InputRoute, _ readBack: ReadBack, _ prepared: ReadyStep) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let lifted = try environment.held.withLock { contacts throws(DomainError<AutomationReason>) -> HeldContact? in
                let overlap = inputs.first { input in input.edges.contains(.down) && contacts[input.contact] != nil }
                return switch overlap {
                case let overlap?: throw .init(subject: "held \(overlap.contact)", reason: .refused)
                case nil: inputs.count == 1 && inputs[0].edges == [.up] ? contacts[inputs[0].contact] : nil
                }
            }
            let allowed = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
            let barred = foreign && InstanceState.Window.listed(in: session.connection, where: \.statusBar).contains { bar in bar.number == prepared.planned.window }
            let target = prepared.planned.window.flatMap { number -> CGWindowID? in
                switch entry {
                case .process(let receiver?) where windowRecords.first(where: { row in row.id == number })?.ownerPID != receiver: nil
                case .process, .window, .focused, .system: number
                }
            }
            let candidates = lifted.map { lifted in [lifted.route] } ?? entry.escalation(window: target)
            let routes = candidates.filter { route in
                let focused = route.kind == InputRoute.Kind.focused
                return allowed.contains(route.kind) && !(foreign && focused)
            }
            let retryable: [PartialCaseKeyPath<AutomationReason>] = [\.refused, \.absent, \.systemShortcut, \.frontElsewhere, \.keyFocusElsewhere, \.covered, \.windowServer]
            let start: (failed: [StepOutcome.Attempt], reached: Result<StepOutcome, DomainError<AutomationReason>>?) = ([], nil)
            let choices = routes.prefix(inputs.allSatisfy { input in input.edges == ActionStep.everyEdge } ? routes.count : 1)
            let delivery = await choices.async.reduce(start) { state, route in
                switch state.reached {
                case .some: state
                case nil:
                    switch await Result(catching: { () async throws(DomainError<AutomationReason>) in
                        try await attempt(route, inputs, readBack, prepared, lifted: lifted, barred: barred, after: state.failed)
                    }) {
                    case .failure(let failure) where retryable.contains(where: { path in failure.reason.is(path) }): (state.failed + [StepOutcome.Attempt(route: route.kind, failure: failure)], nil)
                    case let reached: (state.failed, reached)
                    }
                }
            }
            return switch delivery.reached {
            case let reached?: try reached.get()
            case nil:
                throw .init(
                    subject: step.description,
                    reason: .undelivered(routes: delivery.failed.isEmpty ? [candidates.first?.kind ?? entry.kind: .refused] : delivery.failed.keyed(by: \.route).mapValues(\.failure.reason)))
            }
        }

        private func attempt(
            _ route: InputRoute, _ inputs: [Input], _ readBack: ReadBack, _ prepared: ReadyStep, lifted: HeldContact?, barred: Bool, after failed: [StepOutcome.Attempt]
        ) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let process = session.instance.process.pid
            let pressing = inputs.contains { input in input.contact.is(\.button) }
            let pointed = pressing ? inputs.first?.path.first : nil
            let under = try pointed.flatMap { pointed throws(DomainError<AutomationReason>) in
                try prepared.landing.flatMap { landing throws(DomainError<AutomationReason>) in
                    try ActionStep.window(holding: pointed, of: process, among: [landing.number], windowRecords: windowRecords, connection: session.connection, policy: environment.policy)
                }
            }
            let corners = { (frame: CGRect?) -> [Double] in frame.map { frame in [frame.minX, frame.minY, frame.maxX, frame.maxY] } ?? [] }
            let resolved = inputs.map { input in
                switch lifted {
                case let lifted?:
                    let actual = input.contact.key.flatMap { _ in lifted.release.keyCode }.map { code in Input.Contact.key(.code(code)) } ?? input.contact
                    return Input(contact: actual, path: input.path, hold: input.hold, modifiers: lifted.release.modifiers, schedule: input.schedule, edges: input.edges)
                case nil: return input
                }
            }
            switch (pointed, prepared.landing) {
                case (_?, let landing?)
                where under?.number != landing.number || !corners(landing.frame).elementsEqual(corners(under?.frame), by: { start, end in abs(start - end) <= environment.policy.landingTolerance }):
                    throw DomainError<AutomationReason>(subject: "target under pointer", reason: .notOpen(nearest: []))
                case (nil, _), (_, nil), (_?, _?): break
                }
            let hosted = { () throws(DomainError<AutomationReason>) -> Set<CGWindowID> in
                let rows = InstanceState.Window.listed(in: session.connection, where: \.onScreen)
                let served = try Set(
                    rows.map(\.owner).uniqued().filter { owner throws(DomainError<AutomationReason>) in
                        try owner == process
                            ? true : DomainError<AutomationReason>.catching(subject: "responsible process of \(owner)") { try ProcessResponsibility.responsible(for: owner) == process }
                    })
                return Set(rows.lazy.filter { row in served.contains(row.owner) }.map(\.number))
            }
            let observing = environment.policy.observations
            let drawing = readBack.is(\.change) && !barred && observing.contains(.pixels) ? pictured : nil
            let summoning = try readBack.is(\.change) && barred && observing.contains(.foreground) ? hosted() : nil
            let posting = { () async throws(DomainError<AutomationReason>) -> StepOutcome in
                let delivery = try await environment.timeline(for: resolved, clickState: lifted?.clickState ?? 1, using: lifted?.release.stateID)
                let partials = delivery.partials
                let (shot, missed): ((ref: Int, first: CGImage, second: CGImage)?, [StepOutcome.Attempt]) =
                    switch drawing {
                    case let drawing?:
                        switch await Result(catching: { () async throws(DomainError<AutomationReason>) in (drawing, try await session.still(drawing), try await session.still(drawing)) }) {
                        case .success(let shot): (shot, [])
                        case .failure(let failure): (nil, [StepOutcome.Attempt(route: route.kind, failure: failure)])
                        }
                    case nil: (nil, [])
                    }
                let seen = await session.messages()
                let processed = await session.processed()
                let valued: AsyncStream<Void>? =
                    switch readBack {
                    case .position: session.notices(of: .valueChanged)
                    case .posting, .change, .value: nil
                    }
                let focusEvents = prepared.planned.focusRef != nil && lifted == nil ? await session.messages() : nil
                let received = Atomic<Bool>(false)
                let posted = try await route.post(
                    consume delivery, for: process, connection: session.connection, timeout: session.policy.messagingTimeout, clock: environment.clock,
                    beforeKeyboard: { () async throws(DomainError<AutomationReason>) in
                        switch (prepared.planned.focusRef, focusEvents) {
                        case let (ref?, events?): try await requireKeyboardFocus(ref, seeing: events)
                        case (nil, _), (_, nil): break
                        }
                    },
                    matching: { proving async throws(DomainError<AutomationReason>) in
                        try await confirm(readBack, through: route.kind, seeing: seen, valued: valued, processed: processed, shot: shot, proving: proving) { delivered in
                            received.store(delivered, ordering: .relaxed)
                        }
                    }, onReleased: { control in lifted?.release.discard(control) },
                    onPosted: { recovering in
                        environment.held.withLock { contacts in
                            partials.forEach { partial in
                                switch partial.edge {
                                case .down: _ = recovering.map { release in contacts[inputs[partial.index].contact] = HeldContact(clickState: partial.clickState, route: route, release: release) }
                                case .up: break
                                }
                            }
                        }
                    })
                let released: [DomainError<AutomationReason>] =
                    switch (lifted, posted.proof) {
                    case (let kept?, .success):
                        { () -> [DomainError<AutomationReason>] in
                            _ = environment.held.withLock { contacts in inputs.first.flatMap { input in contacts.removeValue(forKey: input.contact) } }
                            return kept.release.post().errors
                        }()
                    default: []
                    }
                let failures = [posted.restored] + released.map { Optional.some($0) }
                let restored = DomainError<AutomationReason>.joined(failures, subject: route.kind.rawValue)
                let receipt = StepOutcome.InputDelivery(posted: posted.posted, processReceipt: received.load(ordering: .relaxed), sessionTapReceipt: posted.tapped)
                return switch posted.proof {
                case .success(let confirmed):
                    StepOutcome(proof: confirmed.proof, route: route, inputDelivery: receipt, tried: failed + missed + confirmed.tried, evidence: confirmed.evidence, restored: restored)
                case .failure(let failure):
                    StepOutcome(proof: .unanswered, route: route, inputDelivery: receipt, tried: failed + missed + [StepOutcome.Attempt(route: route.kind, failure: failure)], restored: restored)
                }
            }
            let summoned = { (listed: Set<CGWindowID>) async throws(DomainError<AutomationReason>) -> StepOutcome in
                try await session.foregroundGrant.permit(process)
                let fronted = try DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() }
                let fronts: AsyncStream<ApplicationSession.Message>? = await fronted == process ? session.messages() : nil
                let posted = try await posting()
                switch await Result(catching: { () async throws(DomainError<AutomationReason>) -> ApplicationSession.ActivationState? in
                    let shown = try hosted()
                    switch shown.isStrictSubset(of: listed) ? fronts : nil {
                    case let fronts?:
                        switch try await session.next({ change in change[case: \.frontmost] == false ? true : nil }, in: fronts, clock: environment.clock) {
                        case .some: return .restored(back: true)
                        case nil: break
                        }
                    case nil: break
                    }
                    let front = try shown != listed ? DomainError<AutomationReason>.catching { try ProcessSerial.frontProcess() } : nil
                    return front == process ? .foreground : nil
                }) {
                case .success(let activation): return posted.with { outcome in outcome.activation = activation }
                case .failure(let failure): return posted.with { outcome in outcome.tried.append(StepOutcome.Attempt(route: route.kind, failure: failure)) }
                }
            }
            return switch summoning {
            case let listed?: try await summoned(listed)
            case nil: try await posting()
            }
        }

        private func requireKeyboardFocus(_ ref: Int, seeing events: AsyncStream<ApplicationSession.Message>) async throws(DomainError<AutomationReason>) {
            let focused = { @Sendable () async throws(DomainError<AutomationReason>) -> Bool in
                try await session.perform(on: ref) { element throws(DomainError<AutomationReason>) in try element?.acceptsKeyboardFocus() == true }
            }
            let confirmed =
                try await focused()
                ? true
                : session.next(
                    { (change: InstanceEvent.Change) async -> Result<Bool, DomainError<AutomationReason>>? in
                        switch change {
                        case .focused:
                            switch await Result(catching: focused) {
                            case .success(false): nil
                            case let read: read
                            }
                        default: nil
                        }
                    }, in: events, clock: environment.clock)?.get() ?? false
            switch confirmed {
            case true: break
            case false: throw .init(subject: "focus of ref \(ref)", reason: .readBack(nil))
            }
        }

        private func confirm(
            _ readBack: ReadBack, through kind: InputRoute.Kind, seeing events: AsyncStream<ApplicationSession.Message>, valued: AsyncStream<Void>? = nil,
            processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)? = nil, shot: (ref: Int, first: CGImage, second: CGImage)? = nil,
            proving: (userData: ClosedRange<Int64>, stateID: Int64)? = nil, received: @Sendable (Bool) -> Void = { _ in }
        ) async throws(DomainError<AutomationReason>) -> StepOutcome {
            let clock = environment.clock
            let deadline = clock.now.advanced(by: session.policy.messagingTimeout)
            async let arrival = Result { () async throws(DomainError<AutomationReason>) -> Bool in
                let delivered = try await session.delivered(proving, in: processed?.reports, clock: clock)
                received(delivered)
                return delivered
            }
            switch readBack {
            case .posting:
                let local: StepOutcome.Proof = kind == .accessibility ? .accepted : .posted
                return switch await arrival {
                case .success(true): StepOutcome(proof: .delivered)
                case .success(false): StepOutcome(proof: local)
                case .failure(let failure) where failure.reason == .unansweredMayHaveRun: StepOutcome(proof: local, tried: [StepOutcome.Attempt(route: kind, failure: failure)])
                case .failure(let failure): throw failure
                }
            case .change:
                let found = try await session.next(
                    { (change: InstanceEvent.Change) async -> StepOutcome.Evidence? in await session.evidence(of: change, target: target) }, in: events, clock: clock,
                    within: clock.now.duration(to: deadline))
                return switch (found, shot) {
                case (let evidence?, _): StepOutcome(proof: .change, evidence: evidence)
                case (nil, let shot?):
                    switch await Result(catching: { () async throws(DomainError<AutomationReason>) in try await drawn(shot) }) {
                    case .success(let evidence?): StepOutcome(proof: .change, evidence: evidence)
                    case .success(nil): StepOutcome(proof: .unanswered)
                    case .failure(let failure): StepOutcome(proof: .unanswered, tried: [StepOutcome.Attempt(route: kind, failure: failure)])
                    }
                case (nil, nil): StepOutcome(proof: .unanswered)
                }
            case .value(let attribute, let before, let after, let masked):
                let read = { @Sendable () async throws(DomainError<AutomationReason>) -> AttributeValue.Scalar? in
                    try await session.perform(on: target.control) { element throws(DomainError<AutomationReason>) in try element?.value(attribute)?.scalar }
                }
                let first = try await read()
                let awaited: Result<AttributeValue.Scalar?, DomainError<AutomationReason>>? =
                    try await first?.states(after, masked: masked) == true
                    ? .success(first)
                    : session.next(
                        { (change: InstanceEvent.Change) async -> Result<AttributeValue.Scalar?, DomainError<AutomationReason>>? in
                            switch await session.evidence(of: change, target: target) {
                            case .some:
                                switch await Result(catching: read) {
                                case .success(let value?) where value.states(after, masked: masked): .success(value)
                                case .success: nil
                                case .failure(let failure): .failure(failure)
                                }
                            case nil: nil
                            }
                        }, in: events, clock: clock, within: clock.now.duration(to: deadline))
                let value: AttributeValue.Scalar? =
                    switch awaited {
                    case let awaited?: try awaited.get()
                    case nil: try await read()
                    }
                return switch value {
                case let value? where value.states(after, masked: masked): StepOutcome(proof: .value)
                case before: StepOutcome(proof: .unanswered)
                case let value: throw .init(subject: "\(attribute.rawValue) after \(step.description)", reason: .readBack(value))
                }
            case .position(let before):
                let reached: [Double]? = try await Task.withTimeout(session.policy.messagingTimeout, clock: clock) { () async throws(DomainError<AutomationReason>) -> [Double] in
                    let values = valued ?? session.notices(of: .valueChanged)
                    let position = { @Sendable () async throws(DomainError<AutomationReason>) -> [Double] in
                        try await step.scrolled(.reading, on: session, windowRecords: windowRecords, policy: environment.policy)?.position ?? before
                    }
                    let first = try await position()
                    return try await first == before ? values.map { _ in await Result(catching: position) }.first { moved in moved[case: \.success] != before }?.get() ?? before : first
                }
                let after = reached ?? before
                return StepOutcome(proof: after != before && after.count == before.count ? .value : .unanswered)
            }
        }

        private func drawn(_ shot: (ref: Int, first: CGImage, second: CGImage)) async throws(DomainError<AutomationReason>) -> StepOutcome.Evidence? {
            let image = try await session.still(shot.ref)
            return try DomainError<AutomationReason>.catching { try image.drew(after: shot.first, shot.second) } ? StepOutcome.Evidence(ref: shot.ref, change: .drawn) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [STEP_EXECUTION]

    func run(on session: ApplicationSession, clipboard: Int?, environment: InputEnvironment<some Clock<Duration>>) async throws(DomainError<AutomationReason>) -> StepOutcome {
        let allowed = InputRoute.Kind.allowed(from: from, through: environment.policy.through)
        switch (from, allowed.isEmpty) {
        case (.source, _), (_, true): throw .init(subject: description, reason: .undelivered(routes: [from ?? .accessibility: .refused]))
        case (_, false): break
        }
        let path: [Int] =
            switch action {
            case .input(_, let path, _, _, _, _, _, _): path.compactMap { target in target[case: \.element] }
            case .arrange, .press, .set, .select, .replace: []
            }
        let refs = [action.ref].compactMap(\.self) + path
        switch (Task.isCancelled, reference) {
        case (true, _): throw .init(subject: description, reason: .cancelled)
        case (false, let scope?) where scope.binding < 0 && refs.contains(scope.binding) && refs.allSatisfy({ ref in ref == scope.binding || ref >= 0 }): _ = try await session.element(scope)
        case (false, nil) where refs.allSatisfy({ ref in ref >= 0 }): break
        default: throw .init(subject: description, reason: .notOpen(nearest: []))
        }
        return switch (action, reference) {
        case let (.press(_, name), scope?) where (from ?? .accessibility) == .accessibility: try await session.invoke(name, on: scope)
        case (.arrange(let ref, let arrangement, let motion), _): try await session.applyArrangement(arrangement, at: ref, motion: motion, policy: environment.policy, clock: environment.clock)
        case (.set(let ref, let value), _) where ref == clipboard:
            switch try value.text.map({ text throws(DomainError<AutomationReason>) in try Pasteboard.write(text, to: .general) }) {
            case .some: StepOutcome(proof: .accepted)
            case .none: throw .init(subject: "clipboard", reason: .invalidValue(value))
            }
        case (.press(let ref, _), _), (.set(let ref, _), _), (.select(let ref, _), _), (.replace(let ref, _, _), _), (.input(_, _, .some(let ref), _, _, _, _, _), _):
            try await reaching([ref], on: session, environment: environment)
        case (.input(_, let path, .none, _, _, _, _, _), _): try await reaching(path.compactMap { target in target[case: \.element] }, on: session, environment: environment)
        }
    }

    private func reaching(_ refs: [Int], on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(DomainError<AutomationReason>) -> StepOutcome {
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
            outcome.restored = DomainError<AutomationReason>.joined([outcome.restored, scoped.restored], subject: description)
        }
    }

    private func execute(on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(DomainError<AutomationReason>) -> StepOutcome {
        let process = session.instance.process.pid
        let windowRecords = session.connection.windows()
        let changes = await session.messages()
        let placed = await session.placements()
        let scrolled = try await self.scrolled((from ?? .accessibility) == .accessibility ? .writing : .reading, on: session, windowRecords: windowRecords, policy: environment.policy)
        await session.invalidate(window: scrolled?.proof == .value ? scrolled?.host ?? scrolled?.window : nil)
        let prepared: ReadyStep =
            switch (action, scrolled) {
            case (_, .some((_, _, _, let proof?, let report))): ReadyStep(planned: Planned(window: nil, plan: .proven(proof)), revealed: report)
            case (.press(let ref, _), _), (.set(let ref, _), _), (.select(let ref, _), _), (.replace(let ref, _, _), _), (.input(_, _, .some(let ref), _, _, _, _, _), _):
                try await targeting(ref, on: session, environment: environment)
            case (.input(let contact, let path, .none, let hold, let modifiers, let schedule, let edges, let windows), let scrolled):
                try await pointing(
                    contact, along: path, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges, windows: windows, after: (scrolled?.window, scrolled?.position ?? []), on: session,
                    windowRecords: windowRecords, policy: environment.policy)
            case (.arrange, _): throw .init(subject: description, reason: .refused)
            }
        let foreign = prepared.planned.window.flatMap { number in InstanceState.Window.described(number, in: session.connection)?.owner }.map { owner in owner != process } ?? false
        let target = ApplicationSession.ActionTarget(window: (foreign ? prepared.landing?.host : nil) ?? prepared.planned.window, control: prepared.aimed, placed: placed)
        return try await Delivery(
            step: self, session: session, target: target, pictured: session.pictured(prepared.aimed, in: target.window), foreign: foreign, windowRecords: windowRecords, environment: environment
        ).outcome(of: prepared, amid: changes)
    }

    private func targeting(_ ref: Int, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(DomainError<AutomationReason>) -> ReadyStep {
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
        let shown: Int? = keeping ? presented.value.shown : nil
        let planned: Planned =
            switch (shown, presented.activation) {
            case (_?, nil): Planned(window: presented.value.plan.window, plan: .proven(.unchanged))
            case (nil, _), (_?, _?): presented.value.plan
            }
        return ReadyStep(planned: planned, activation: presented.activation, openedContainer: shown, unrestored: presented.restored, aimed: ref)
    }

    private func pointing(
        _ contact: Input.Contact, along path: [PointerTarget], hold: Duration, modifiers: Set<Modifier>, schedule: Input.Schedule, edges: Set<ActionStep.Edge>, windows: [CGWindowID],
        after scrolled: (window: CGWindowID?, position: [Double]), on session: ApplicationSession, windowRecords: [WindowRecord], policy: ActionPolicy
    ) async throws(DomainError<AutomationReason>) -> ReadyStep {
        let process = session.instance.process.pid
        let reached = try await Array(
            path.async.map { target in
                await Result { () async throws(DomainError<AutomationReason>) in
                    switch target {
                    case .point(let sample): (sample: sample, window: CGWindowID?.none, tried: [StepOutcome.Attempt](), scrolled: StepOutcome.Scrolled?.none)
                    case .element(let ref): try await session.perform(on: ref) { element throws(DomainError<AutomationReason>) in try Self.reach(element, at: ref, by: contact) }
                    }
                }
            }
        ).map { reached throws(DomainError<AutomationReason>) in try reached.get() }
        let samples = reached.map(\.sample)
        let numbers = windows + reached.compactMap(\.window)
        let landing = try samples.first.flatMap { start throws(DomainError<AutomationReason>) in
            try Self.window(holding: start, of: process, among: numbers, windowRecords: windowRecords, connection: session.connection, policy: policy)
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
                switch ancestor.role {
                case _ where try ancestor.offers(.press): .some((ancestor, .pressed))
                case .some(.row): .some((ancestor, .selected))
                case .some(.window), .some(.application): .some(nil)
                case .some, nil: nil
                }
            }
        }.flatMap(\.self)
        let named: (element: AXUIElement, resolution: StepOutcome.Resolved)? =
            switch meant {
            case let meant?: await session.reference(of: meant.element).map { ref in (element: meant.element, resolution: StepOutcome.Resolved(ref: ref, effect: meant.effect)) }
            case nil: nil
            }
        let pressed: Planned? =
            switch named {
            case let named?: try await ActionStep(action: .press(ref: named.resolution.ref, action: .press), from: from).plan(on: named.element, in: session, presented: false, policy: policy)
            case nil: nil
            }
        let resolution: StepOutcome.Resolved? =
            switch pressed?.plan {
            case .proven, .answered: named?.resolution
            case .posting, .opening, nil: nil
            }
        let tried = reached.flatMap(\.tried)
        let planned: Planned =
            switch (pressed, route) {
            case let (pressed?, _) where !pressed.plan.is(\.opening): Planned(window: pressed.window ?? window, plan: pressed.plan, tried: tried + pressed.tried, focusRef: pressed.focusRef)
            case (_, let route?):
                Planned(
                    window: window,
                    plan: .posting(
                        route: route, inputs: [Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)],
                        readBack: scrolled.position.isEmpty ? ReadBack(contact: contact, edges: edges) : .position(before: scrolled.position)), tried: tried)
            case (_, nil): throw DomainError<AutomationReason>(subject: description, reason: .absent)
            }
        return ReadyStep(planned: planned, landing: landing, resolution: resolution, revealed: reached.compactMap(\.scrolled).last, aimed: aimed)
    }
}
