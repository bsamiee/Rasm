internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import IdentifiedCollections
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct Delivery<Timing: Clock<Duration>>: Sendable {
        let step: ActionStep
        let session: ApplicationSession
        let target: ApplicationSession.ActionTarget
        let pictured: Int?
        let foreign: Bool
        let windowRecords: IdentifiedArrayOf<WindowRecord>
        let environment: InputEnvironment<Timing>

        func outcome(of prepared: ReadyStep, amid changes: AsyncStream<ApplicationSession.Message>) async throws(AutomationError) -> StepOutcome {
            let confirmed: StepOutcome =
                switch prepared.planned.plan {
                case .posting(let entry, let inputs, let readBack): try await deliver(inputs, along: entry, readBack, prepared)
                case .pressing(let element, let action, let readBack, let expectation):
                    try await press(element, action: action, readBack: readBack, expectation: expectation, prepared: prepared, amid: changes)
                case .proven(.accepted): await acceptedOutcome(activation: prepared.activation, amid: changes)
                case .proven(let proof): StepOutcome(proof: proof)
                case .answered(let readBack): await confirmAccessibility(readBack, seeing: changes)
                case .opening: StepOutcome(proof: .change)
                }
            let (affected, scrolled, attempts): (CGWindowID?, StepOutcome.Scrolled?, [StepOutcome.Attempt]) =
                switch await Result(catching: { () async throws(AutomationError) in
                    try await confirmed.route != nil && confirmed.proof == .value ? step.scrolled(.reporting, on: session, windowRecords: windowRecords, policy: environment.policy) : nil
                }) {
                case .success(let report): (report?.host ?? report?.window, report?.scrolled, [])
                case .failure(let failure): (nil, nil, [StepOutcome.Attempt(route: confirmed.route?.kind ?? .accessibility, failure: failure)])
                }
            await session.invalidate(window: affected)
            return StepOutcome(
                proof: confirmed.proof, frame: prepared.planned.frame, route: confirmed.route, inputDelivery: confirmed.inputDelivery, tried: prepared.planned.tried + confirmed.tried + attempts,
                activation: confirmed.activation ?? prepared.activation, scrolled: scrolled ?? prepared.revealed, resolved: prepared.resolution, evidence: confirmed.evidence,
                openedContainer: prepared.openedContainer, restored: AutomationError([prepared.planned.restored, confirmed.restored, prepared.unrestored]))
        }

        private func isUnrelated(window number: CGWindowID?) -> Bool {
            let process = session.instance.process.pid
            let owner = number.flatMap { number in windowRecords[id: number]?.ownerPID ?? (try? session.connection.window(id: number, reading: []))?.ownerPID }
            return owner.map { owner in owner != process && Result(catching: { () throws(Errno) in try ProcessInstance.responsible(for: owner) }) != .success(process) } ?? foreign
        }

        private func press(
            _ element: AXUIElement, action: NSAccessibility.Action, readBack: ReadBack?, expectation: PressExpectation, prepared: ReadyStep, amid changes: AsyncStream<ApplicationSession.Message>
        ) async throws(AutomationError) -> StepOutcome {
            let process = session.instance.process.pid
            let allowed = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
            let front = try ProcessSerial.frontPID
            let windowID = target.window ?? prepared.planned.window ?? windowRecords.first { row in row.isDocumentWindow(of: process) }?.id
            let unrelated = isUnrelated(window: windowID)
            let activation: InputRoute.WindowActivation? =
                try front != process && allowed.contains(.focused) && !unrelated
                ? windowID.flatMap { number throws(AutomationError) in try InputRoute.activation(for: number, host: process, connection: session.connection, windowRecords: windowRecords) } : nil
            let windowChanged = merge(session.notices(of: .focusedWindowChanged), session.notices(of: .mainWindowChanged))
            let activated = try await InputRoute.withActivation(
                activation, connection: session.connection,
                onActivated: { activation, opened async throws(AutomationError) in try await activateAndPromote(activation, opened: opened, seeing: windowChanged) },
                { () async throws(AutomationError) -> StepOutcome in
                    let answer = try await session.press(element, action: action)
                    switch answer {
                    case .success:
                        switch readBack {
                        case let readBack?: return await confirmAccessibility(readBack, seeing: changes)
                        case nil:
                            return try await session.accessibility.ask(element) { element in element.changed(by: action, expectation: expectation) }
                                ? StepOutcome(proof: .value) : await acceptedOutcome(activation: prepared.activation, amid: changes)
                        }
                    default:
                        let failure = AutomationError(answer, process: element.process, call: .action)
                        switch failure {
                        case .unansweredMayHaveRun:
                            return await confirmAccessibility(.change, seeing: changes).with { outcome in outcome.tried.insert(StepOutcome.Attempt(route: .accessibility, failure: failure), at: 0) }
                        default: throw failure
                        }
                    }
                })
            let restored = AutomationError([activated.promoted, activated.closed])
            return switch activated.value {
            case .success(let outcome): outcome.with { updated in updated.restored = AutomationError([updated.restored, restored]) }
            case .failure(let failure): throw failure.adding([restored])
            }
        }

        private func deliver(_ inputs: [Input<Sample>], along entry: InputRoute, _ readBack: ReadBack, _ prepared: ReadyStep) async throws(AutomationError) -> StepOutcome {
            let lifted = try environment.held.withLock { contacts throws(AutomationError) -> HeldContact? in
                let overlap = inputs.first { input in input.pacing.edge != .up && contacts[input.contact] != nil }
                return switch overlap {
                case .some: throw .refused
                case nil: inputs.count == 1 && inputs[0].pacing.edge == .up ? contacts[inputs[0].contact] : nil
                }
            }
            let allowed = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
            let barred = try foreign ? InstanceState.Window.listed(in: session.connection, where: \.statusBar).contains { bar in bar.number == prepared.planned.window } : false
            let target = prepared.planned.window ?? entry.number
            let process = session.instance.process.pid
            let front = try ProcessSerial.frontPID
            let unrelated = isUnrelated(window: entry.number)
            let focusing =
                !unrelated && allowed.contains(.focused)
                && (step.from == .focused
                    || (step.from ?? .accessibility) == .accessibility && front != process
                        && inputs.contains { input in input.contact.key != nil || input.contact.text != nil || input.contact.button != nil })
                && ((windowRecords[id: entry.number] ?? (try? session.connection.window(id: entry.number, reading: [])))?.isTransientSurface != true)
                && ((windowRecords[id: target] ?? (try? session.connection.window(id: target, reading: [])))?.isTransientSurface != true)
            let route: InputRoute =
                switch (lifted, entry) {
                case (let lifted?, _): lifted.route
                case (nil, .window(let number)) where focusing && number != 0: .focused(number: number)
                case (nil, _): entry
                }
            let unrelatedReceiver = route.number == entry.number ? unrelated : isUnrelated(window: route.number)
            let receiving = !unrelatedReceiver || (barred && route.kind == .window && route.number == target)
            return switch allowed.contains(route.kind) && receiving {
            case true: try await attempt(route, inputs, readBack, prepared, lifted: lifted, barred: barred)
            case false: throw .undelivered(routes: [StepOutcome.Attempt(route: route.kind, failure: .refused)])
            }
        }

        private func attempt(
            _ route: InputRoute, _ inputs: [Input<Sample>], _ readBack: ReadBack, _ prepared: ReadyStep, lifted: HeldContact?, barred: Bool
        ) async throws(AutomationError) -> StepOutcome {
            let process = session.instance.process.pid
            let pressing = inputs.contains { input in input.contact.button != nil }
            let pointed = pressing ? inputs.first?.path.first : nil
            let under: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)? =
                switch pointed {
                case nil: nil
                case let pointed?:
                    try await ActionStep.window(
                        holding: pointed, of: process, among: prepared.landing.map { landing in [landing.number] } ?? [], windowRecords: windowRecords, on: session, policy: environment.policy)
                }
            let pressed: PressSurface? =
                switch (inputs.contains(where: { input in input.contact.button != nil && input.pacing.edge != .up }) ? under : nil, pointed) {
                case (let under?, let pointed?):
                    try await PressSurface.inspect(windows: Set([under.number, under.host].compactMap(\.self)), under: under.element, at: CGPoint(x: pointed.at.x, y: pointed.at.y), in: session)
                case (nil, _), (_, nil): nil
                }
            switch pressed {
            case let surface? where surface.startsWindowSession(within: environment.policy.resizeMargin): throw AutomationError.startsWindowDrag
            case .some, nil: ()
            }
            let corners = { (frame: CGRect) -> [Double] in [frame.minX, frame.minY, frame.maxX, frame.maxY] }
            let resolved = inputs.map { input in
                lifted.map { lifted in
                    Input(
                        input.contact.key.flatMap { _ in lifted.release.keyCode }.map { code in InputContact.key(.code(code)) } ?? input.contact, along: input.path,
                        modifiers: lifted.release.modifiers, pacing: input.pacing)
                } ?? input
            }
            switch (pointed, prepared.landing, under) {
            case (_?, _?, nil): throw AutomationError.notOpen(nearest: nil)
            case (_?, let landing?, let under?)
            where under.number != landing.number || !corners(landing.frame).elementsEqual(corners(under.frame), by: { start, end in abs(start - end) <= environment.policy.landingTolerance }):
                throw AutomationError.notOpen(nearest: nil)
            case (nil, _, _), (_, nil, _), (_?, _?, _?): ()
            }
            let hosted = { () throws(AutomationError) -> Set<CGWindowID> in
                let rows = try InstanceState.Window.listed(in: session.connection, where: \.onScreen)
                let served = try InstanceState.Window.servers(among: rows, for: process)
                return Set(rows.lazy.filter { row in served.contains(row.owner) }.map(\.number))
            }
            let observing = environment.policy.observations
            let drawing: Capture.Source? =
                (readBack.change != nil || readBack.pixels != nil) && !barred && observing.contains(.pixels)
                ? pictured.map(Capture.Source.element(ref:)) ?? target.window.map { number in .windows(numbers: [number]) } : nil
            let summoning = try readBack.change != nil && barred ? environment.policy.foreground.map { consent throws(AutomationError) in (listed: try hosted(), consent: consent) } : nil
            let posting = { () async throws(AutomationError) -> StepOutcome in
                let delivery = try await environment.timeline(for: resolved, clickState: lifted?.clickState ?? 1, using: lifted?.release.stateID)
                let partials = delivery.partials
                let (shot, missed): ((source: Capture.Source, first: CGImage, second: CGImage)?, [StepOutcome.Attempt]) =
                    switch drawing {
                    case let drawing?:
                        switch await Result(catching: { () async throws(AutomationError) in (drawing, try await session.still(drawing), try await session.still(drawing)) }) {
                        case .success(let shot): (shot, [])
                        case .failure(let failure): (nil, [StepOutcome.Attempt(route: route.kind, failure: failure)])
                        }
                    case nil: (nil, [])
                    }
                let typing = inputs.contains { input in input.contact.key != nil || input.contact.text != nil }
                let readText: (@Sendable () async -> TextState?)? = readBack.change != nil && typing ? { @Sendable in await textState() } : nil
                let beforeText: TextState? = await readText?()
                let textCheck: (before: TextState, read: @Sendable () async -> TextState?)? = readText.flatMap { read in beforeText.map { before in (before, read) } }
                let seen = await session.messages()
                let receipts = await session.eventReports()
                let windowChanged = merge(session.notices(of: .focusedWindowChanged), session.notices(of: .mainWindowChanged))
                let valued: AsyncStream<Void>? =
                    switch readBack {
                    case .position: session.notices(of: .valueChanged)
                    case .posting, .change, .pixels, .value: nil
                    }
                let focus = lifted == nil ? prepared.planned.focus : nil
                let focusEvents: AsyncStream<ApplicationSession.Message>? =
                    switch focus {
                    case .some: await session.messages()
                    case nil: nil
                    }
                let focusNotices = focus.map { _ in merge(session.notices(of: .focusedUIElementChanged), session.notices(of: .selectedTextChanged)) }
                let focusWindowNotices = focus.map { _ in merge(session.notices(of: .focusedWindowChanged), session.notices(of: .mainWindowChanged)) }
                let dropping = inputs.contains { input in input.contact.button != nil && input.pacing.edge != .down && (input.path.count > 1 || lifted != nil) }
                let notices = dropping ? session.dragNotices.stream() : nil
                let received = Atomic<Bool>(false)
                let posted = try await route.post(
                    consume delivery, for: process, connection: session.connection, clock: environment.clock,
                    landing: prepared.landing.flatMap { $0.number == route.number ? ($0.owner, $0.frame, environment.policy.landingTolerance) : nil },
                    onActivated: { activation, opened async throws(AutomationError) in try await activateAndPromote(activation, opened: opened, seeing: windowChanged) },
                    beforeKeyboard: { () async throws(AutomationError) in
                        switch (focus, focusEvents, focusNotices, focusWindowNotices) {
                        case (let focus?, let events?, let focusNotices?, let windowNotices?):
                            try await requireKeyboardFocus(
                                focus, seeing: events, focusNotices: focusNotices, windowNotices: windowNotices,
                                retryFocus: route.kind == .focused && !inputs.contains { input in input.contact.button != nil })
                        default: ()
                        }
                    },
                    matching: { proving async throws(AutomationError) in
                        try await answered(by: notices) { () async throws(AutomationError) in
                            try await confirm(readBack, through: route.kind, seeing: seen, valued: valued, receipts: receipts, shot: shot, textCheck: textCheck, proving: proving) { delivered in
                                received.store(delivered, ordering: .relaxed)
                            }
                        }
                    }, onReleased: { control in lifted?.release.discard(control) },
                    onPosted: { recovering in
                        environment.held.withLock { contacts in
                            partials.forEach { partial in
                                switch (partial.edge, recovering) {
                                case (.down, let release?): contacts[inputs[partial.index].contact] = HeldContact(clickState: partial.clickState, route: route, release: release)
                                case (.down, nil), (.up, _): ()
                                }
                            }
                        }
                    })
                let released: [AutomationError] =
                    switch (lifted, posted.proof) {
                    case (.some, .success): environment.held.withLock { contacts in inputs.first.flatMap { input in contacts.removeValue(forKey: input.contact) } }?.release.post().errors ?? []
                    case (nil, _), (_, .failure): []
                    }
                let failures = [posted.restored] + released.map { Optional.some($0) }
                let restored = AutomationError(failures)
                let receipt = StepOutcome.InputDelivery(posted: posted.posted, processReceipt: received.load(ordering: .relaxed))
                return switch posted.proof {
                case .success(let confirmed):
                    StepOutcome(proof: confirmed.proof, route: route, inputDelivery: receipt, tried: missed + confirmed.tried, evidence: confirmed.evidence, restored: restored)
                case .failure(let failure):
                    StepOutcome(proof: .unanswered, route: route, inputDelivery: receipt, tried: missed + [StepOutcome.Attempt(route: route.kind, failure: failure)], restored: restored)
                }
            }
            let summoned = { (listed: Set<CGWindowID>, consent: ForegroundConsent) async throws(AutomationError) -> StepOutcome in
                try await session.foregroundGrant.permit(process, consent)
                let fronted = try ProcessSerial.frontPID
                let fronts: AsyncStream<ApplicationSession.Message>? = await fronted == process ? session.messages() : nil
                let posted = try await posting()
                return
                    switch await Result(catching: { () async throws(AutomationError) -> ApplicationSession.ActivationState? in
                        let shown = try hosted()
                        let receded: Bool? =
                            switch (shown.isStrictSubset(of: listed), fronts) {
                            case (true, let fronts?): try await session.next({ message in message.signal?.frontmost == false ? true : nil }, in: fronts, clock: environment.clock)
                            default: nil
                            }
                        return switch receded {
                        case .some: .restored(back: true)
                        case nil: try (shown != listed ? ProcessSerial.frontPID : nil) == process ? .foreground : nil
                        }
                    })
                {
                case .success(let activation): posted.with { outcome in outcome.activation = activation }
                case .failure(let failure): posted.with { outcome in outcome.tried.append(StepOutcome.Attempt(route: route.kind, failure: failure)) }
                }
            }
            return switch summoning {
            case let summoning?: try await summoned(summoning.listed, summoning.consent)
            case nil: try await posting()
            }
        }
    }
}
