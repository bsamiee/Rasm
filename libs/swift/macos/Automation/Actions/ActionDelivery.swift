internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import CoreGraphics
internal import Encoding
internal import Foundation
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
        private struct InputEvidence: Sendable {
            let events: AsyncStream<ApplicationSession.Message>
            let shot: Result<(source: Capture.Source, first: CGImage, second: CGImage), AutomationError>?
            let text: TextState?
        }

        let step: ActionStep
        let session: ApplicationSession
        let target: ApplicationSession.ActionTarget
        let pictured: ElementReference?
        let foreign: Bool
        let windowRecords: IdentifiedArrayOf<WindowRecord>
        let environment: InputEnvironment<Timing>

        func outcome(of prepared: PreparedStep, scroll: ScrollArea?, amid changes: AsyncStream<ApplicationSession.Message>) async throws(AutomationError) -> StepOutcome {
            let confirmed: StepOutcome =
                switch prepared.planned.plan {
                case .posting(let entry, let inputs, let readBack): try await deliver(inputs, along: entry, readBack, prepared)
                case .pressing(let element, let action, let readBack, let expectation): try await press(element, action: action, readBack: readBack, expectation: expectation, prepared: prepared)
                case .proven(.accepted): await acceptedOutcome(activation: prepared.activation, amid: changes)
                case .proven(let proof): StepOutcome(proof: proof)
                case .answered(let readBack): await confirmAccessibility(readBack, seeing: changes)
                case .uncertain(let readBack): await confirmAccessibility(readBack, seeing: changes, uncertain: true)
                case .opening: StepOutcome(proof: .change)
                }
            let report: Result<StepOutcome.Scrolled, AutomationError>?
            switch (scroll, confirmed.proof) {
            case (let area?, .value), (let area?, .scrollLimit):
                await session.invalidate(window: area.host ?? area.window)
                report = await Result { () async throws(AutomationError) in try await area.report(within: environment.policy.rowSearchBudget) }
            default: report = nil
            }
            let route: InputRoute? =
                switch prepared.planned.plan {
                case .posting: confirmed.route
                case .proven(.unchanged): nil
                case .proven, .pressing, .answered, .uncertain, .opening: .accessibility
                }
            let observed = AutomationError([prepared.planned.observationFailure, confirmed.observationFailure, report?[case: \.failure]])
            return StepOutcome(
                proof: confirmed.proof, frame: prepared.planned.frame, route: route, inputDelivery: confirmed.inputDelivery, tried: prepared.planned.tried + confirmed.tried, observationFailure: observed,
                activation: confirmed.activation ?? prepared.activation, scrolled: report?[case: \.success] ?? prepared.revealed, resolved: prepared.resolution, evidence: confirmed.evidence,
                openedContainer: prepared.openedContainer, restored: AutomationError([prepared.planned.restored, confirmed.restored, prepared.unrestored]))
        }

        private func record(_ number: CGWindowID) throws(AutomationError) -> WindowRecord? {
            try AutomationError.catching { try windowRecords[id: number] ?? session.connection.window(id: number, reading: []) }
        }

        // --- [ACCESSIBILITY_ACTIONS]

        private func press(_ element: Element, action: NSAccessibility.Action, readBack: ReadBack?, expectation: PressExpectation, prepared: PreparedStep) async throws(AutomationError) -> StepOutcome
        {
            let process = session.instance.process.pid
            let allowed = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
            let front = try ProcessSerial.frontPID
            let windowID = target.window ?? prepared.planned.window ?? windowRecords.first { row in row.isDocumentWindow(of: process) }?.id
            let activation: InputRoute.WindowActivation? =
                switch try windowID.flatMap(record) {
                case let window? where front != process && allowed.contains(.focused) && !window.isTransientSurface && window.serves(process):
                    try InputRoute.activation(for: window, receiving: window.ownerPID, host: session.instance.process)
                default: nil
                }

            let activated = try await InputRoute.withActivation(
                activation, connection: session.connection,
                onActivated: activateAndPromote,
                { () async throws(AutomationError) -> StepOutcome in
                    let changes = session.live.stream()
                    let uncertain: Bool
                    do throws(AutomationError) {
                        try await session.press(element, action: action)
                        uncertain = false
                    } catch where error == .unansweredMayHaveRun { uncertain = true }
                    switch readBack {
                    case let readBack?: return await confirmAccessibility(readBack, seeing: changes, uncertain: uncertain)
                    case nil: break
                    }
                    let changed = await Result { () async throws(AccessibilityError) in try await expectation.changed(by: action, on: element) }
                    let observed: StepOutcome =
                        switch (changed, uncertain) {
                        case (.success(true), _): StepOutcome(proof: .value, tried: uncertain ? [.accessibility(.unansweredMayHaveRun)] : [])
                        case (_, true): await confirmAccessibility(.change, seeing: changes, uncertain: true)
                        case (_, false): await acceptedOutcome(activation: prepared.activation, amid: changes)
                        }
                    return switch changed {
                    case .failure(let error): observed.with { $0.observationFailure = AutomationError([$0.observationFailure, AutomationError(error)]) }
                    case .success: observed
                    }
                })
            return switch activated.value {
            case .success(let outcome): outcome.with { updated in updated.restored = AutomationError([updated.restored, activated.closed]) }
            case .failure(let failure): throw failure.adding([activated.closed])
            }
        }

        private func eventReports(for owner: ProcessInstance) async -> (reports: AsyncStream<ApplicationSession.EventReceipt>?, helper: NotificationStream?, failure: AutomationError?) {
            switch owner {
            case session.instance.process: return (await session.eventReports(), nil, nil)
            default: break
            }
            do throws(AutomationError) {
                let app = try AutomationError.catching { try session.accessibility.application(owner) }
                let supported = try await AutomationError.catching {
                    try await app.access { raw throws(AccessibilityError) in try raw.value(.supportsEventProcessedNotification)?.flag.required() }
                }
                switch supported {
                case true?: break
                default: return (nil, nil, nil)
                }
                let feed = try await AutomationError.catching { try await session.accessibility.worker(for: owner).notifications(for: [.eventProcessed]) }
                return (nil, feed, nil)
            } catch { return (nil, nil, error) }
        }

        private func received(
            _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?, by owner: ProcessInstance, reports: AsyncStream<ApplicationSession.EventReceipt>?, helper: NotificationStream?,
            observed: @escaping @Sendable (Int) -> Void
        ) async throws(AutomationError) -> Bool {
            switch proving {
            case let proof? where reports != nil || helper != nil:
                @Sendable func matches(_ event: ApplicationSession.EventReceipt) -> Bool {
                    switch event.stateID == proof.stateID && proof.userData.contains(event.userData) {
                    case false: return false
                    case true:
                        observed(Int(event.userData - proof.userData.lowerBound) + 1)
                        return event.userData == proof.userData.upperBound
                    }
                }
                let (final, sink) = AsyncStream<ApplicationSession.EventReceipt>.makeStream()
                let reader = Task {
                    defer { sink.finish() }
                    let result: ApplicationSession.EventReceipt?
                    switch helper {
                    case let helper?:
                        let decoded = helper.results().compactMap { reply in
                            reply[case: \.success].flatMap { ApplicationSession.EventReceipt.decode($0.fields, from: getpid()) }
                        }
                        result = await decoded.first(where: matches)
                    case nil: result = await reports?.first(where: matches)
                    }
                    _ = result.map { sink.yield($0) }
                }
                defer {
                    reader.cancel()
                    await reader.value
                }
                do throws(AutomationError) { return try await session.delivered(proof, in: final, clock: environment.clock) }
                catch where error == .system(.noSuchProcess) && !owner.hasExited { return false }
            default: return false
            }
        }

        // --- [INPUT_EVENTS]

        private func deliver(_ inputs: [Input<Sample>], along entry: CGWindowID, _ readBack: ReadBack, _ prepared: PreparedStep) async throws(AutomationError) -> StepOutcome {
            let lifted = try environment.held.withLock { contacts throws(AutomationError) -> HeldContact? in
                let overlap = inputs.first { input in input.pacing.edge != .up && contacts[input.contact] != nil }
                return switch overlap {
                case .some: throw .refused
                case nil: inputs.count == 1 && inputs[0].pacing.edge == .up ? contacts[inputs[0].contact] : nil
                }
            }
            let allowed = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
            let barred = try foreign ? InstanceState.Window.listed(in: session.connection, where: \.statusBar).contains { bar in bar.number == prepared.planned.window } : false
            let process = session.instance.process.pid
            let entryWindow = try record(entry)
            let receiver: WindowRecord =
                switch lifted?.window ?? entryWindow {
                case let receiver?: receiver
                case nil: throw .absent
                }
            let host = target.window ?? entry
            let destination: WindowRecord? =
                switch host {
                case entry: entryWindow
                default: try record(host)
                }
            let keyboard = lifted == nil && inputs.contains { $0.contact.isKeyboard }
            let related = receiver.serves(process)
            let background = try ProcessSerial.frontPID != process
            let promoting = step.from == .focused || prepared.planned.needsPromotion || step.from != .window && background && inputs.contains { $0.contact.isKeyboard || $0.contact.button != nil }
            let focusing = related && !receiver.isTransientSurface && destination?.isTransientSurface != true && allowed.contains(.focused) && promoting
            let route: InputRoute =
                switch lifted {
                case let lifted?: lifted.route
                case nil where focusing: .focused(number: entry)
                case nil: .window(number: entry)
                }
            let receiving = related || (barred && route.kind == .window && route.number == host)
            let keyboardWindow: WindowRecord? =
                switch (allowed.contains(route.kind) && receiving, keyboard, destination) {
                case (false, _, _): throw .undelivered(routes: prepared.planned.tried)
                case (true, true, nil): throw .notOpen(nearest: nil)
                case (true, true, let window?): window
                case (true, false, _): nil
                }
            let activation: InputRoute.WindowActivation? =
                switch (route, lifted) {
                case (.focused, nil): try InputRoute.activation(for: destination ?? receiver, receiving: receiver.ownerPID, host: session.instance.process)
                default: nil
                }
            return try await attempt(route, inputs, readBack, prepared, receiver: receiver, keyboardWindow: keyboardWindow, activation: activation, lifted: lifted, barred: barred)
        }

        private func attempt(
            _ route: InputRoute, _ inputs: [Input<Sample>], _ readBack: ReadBack, _ prepared: PreparedStep, receiver: WindowRecord, keyboardWindow: WindowRecord?, activation: InputRoute.WindowActivation?, lifted: HeldContact?, barred: Bool
        ) async throws(AutomationError) -> StepOutcome {
            let process = session.instance.process.pid
            let pointer = inputs.first { $0.contact.button != nil }
            let pointed = pointer?.path.first
            let under: WindowLanding? =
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
            where under.number != landing.number || under.owner != landing.owner || !landing.frame.edgesMatch(under.frame, within: environment.policy.landingTolerance):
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
                ? pictured.map { ref in Capture.Source.element(ref: ref) } ?? target.window.map { number in .windows(numbers: [number]) } : nil
            let summoning = try readBack.change != nil && barred ? environment.policy.foreground.map { consent throws(AutomationError) in (listed: try hosted(), consent: consent) } : nil
            let posting = { () async throws(AutomationError) -> StepOutcome in
                let delivery = try await environment.timeline(for: resolved, clickState: lifted?.clickState ?? 1, using: lifted?.release.stateID)
                let partials = delivery.partials
                let typing = inputs.contains { input in input.contact.key != nil || input.contact.text != nil }
                let focus = keyboardWindow.flatMap { _ in prepared.planned.focus }
                let preparedFocus = prepared.planned.needsPromotion || focus?.selection != nil
                let evidence = Mutex<InputEvidence?>(nil)
                @Sendable func requireFocus() async throws(AutomationError) {
                    switch keyboardWindow {
                    case let host?: try await requireKeyboardWindow(host, receiving: receiver, through: route.kind)
                    case nil: return
                    }
                    switch focus {
                    case let focus? where try await !focus.element.acceptsKeyboardFocus(within: session.policy.lineageLimit): throw .readBack(nil)
                    default: break
                    }
                }
                @Sendable func observe() async throws(AutomationError) {
                    switch focus {
                    case let focus?: try await requireKeyboardFocus(focus.element)
                    case nil: ()
                    }
                    let shot: Result<(source: Capture.Source, first: CGImage, second: CGImage), AutomationError>? =
                        switch drawing {
                        case let source?: await Result { () async throws(AutomationError) in (source, try await session.still(source), try await session.still(source)) }
                        case nil: nil
                        }
                    let before: TextState? =
                        switch typing && readBack.change != nil {
                        case true: await textState()
                        case false: nil
                        }
                    try await requireFocus()
                    try await AutomationError.catching {
                        switch (focus?.element, focus?.selection) {
                        case (let element?, let selection?) where try await !element.selectionMatches(selection): throw AutomationError.readBack(nil)
                        default: ()
                        }
                    }
                    let sample = InputEvidence(events: session.live.stream(), shot: shot, text: before)
                    evidence.withLock { $0 = sample }
                }
                let owner: ProcessInstance =
                    switch lifted {
                    case let held?: held.receiver
                    case nil where receiver.ownerPID == process: session.instance.process
                    case nil: try AutomationError.catching { try ProcessInstance(of: receiver.ownerPID) }
                    }
                let (reports, helper, registration) = await eventReports(for: owner)
                defer { await helper?.close() }
                let observed = Mutex<Int?>(nil)
                let valued = readBack.position.map { _ in session.notices(of: .valueChanged) }
                let dropping = inputs.contains { input in input.contact.button != nil && input.pacing.edge != .down && (input.path.count > 1 || lifted != nil) }
                let notices = dropping ? session.dragNotices.stream() : nil
                var retireLifted = false
                let posted = try await route.post(
                    consume delivery, for: process, connection: session.connection, clock: environment.clock, expected: (receiver, owner), activation: activation,
                    landing: prepared.landing.flatMap { $0.number == route.number ? ($0.owner, $0.frame, environment.policy.landingTolerance) : nil },
                    onActivated: activateAndPromote,
                    beforePrimaryInput: observe, beforeStroke: requireFocus,
                    matching: { proving async throws(AutomationError) in
                        let arrival = Deferred<Bool, AutomationError>()
                        async let receipt = { () async -> Result<Bool, AutomationError> in
                            let status = await Result { () async throws(AutomationError) in
                                try await received(proving, by: owner, reports: reports, helper: helper) { index in observed.withLock { $0 = max($0 ?? 0, index) } }
                            }
                            arrival.resolve(with: status)
                            return status
                        }()
                        let result = await Result { () async throws(AutomationError) in
                            try await answered(by: notices) { () async throws(AutomationError) in
                                let before = evidence.withLock(\.self)
                                return try await confirm(
                                    readBack, through: route.kind, seeing: before?.events ?? .finished, valued: valued, shot: try? before?.shot?.get(), textCheck: before?.text,
                                    ignoringFocusAndSelection: preparedFocus
                                ) { await arrival.outcome() == .success(true) }
                            }
                        }
                        return await (result, receipt)
                    }, onReleased: { control in retireLifted = lifted?.release.discard(control) == true || retireLifted },
                    onPosted: { recovering in
                        retireLifted = lifted != nil
                        switch recovering {
                        case let release?:
                            environment.held.withLock { contacts in
                                partials.filter { $0.edge == .down }.forEach { partial in
                                    contacts[inputs[partial.index].contact] = HeldContact(clickState: partial.clickState, route: route, window: receiver, receiver: owner, release: release)
                                }
                            }
                        case nil: ()
                        }
                    })
                func failed(_ failure: AutomationError) -> StepOutcome {
                    StepOutcome(proof: .unanswered, tried: [.init(route: route.kind, failure: failure)])
                }
                let (confirmed, arrival): (StepOutcome, Result<Bool, AutomationError>?) =
                    switch posted.proof {
                    case .failure(let error): (failed(error), nil)
                    case .success((.failure(.dropRefused), let receipt)): (failed(.dropRefused), receipt)
                    case .success((.failure(let error), let receipt)): (StepOutcome(proof: .unanswered, observationFailure: error), receipt)
                    case .success((.success(let outcome), let receipt)): (outcome, receipt)
                    }
                let released: [AutomationError] =
                    switch (retireLifted, inputs.first) {
                    case (true, let input?): environment.held.withLock { $0.removeValue(forKey: input.contact) }?.release.post() ?? []
                    default: []
                    }
                let receipt = StepOutcome.InputDelivery(posted: posted.posted, processReceipt: arrival == .success(true), receivedEvent: observed.withLock(\.self), uncertain: arrival == .failure(.unansweredMayHaveRun))
                let captureFailure: AutomationError? = evidence.withLock { sample in
                    switch sample?.shot {
                    case .failure(let failure)?: failure
                    default: nil
                    }
                }
                let restoration: [AutomationError?] = [posted.restored] + released.map(Optional.some)
                return confirmed.with { outcome in
                    outcome.proof = outcome.proof == .posted && receipt.processReceipt ? .delivered : outcome.proof
                    outcome.route = route
                    outcome.inputDelivery = receipt
                    outcome.observationFailure = AutomationError([outcome.observationFailure, captureFailure, registration, arrival?[case: \.failure]])
                    outcome.restored = AutomationError([outcome.restored] + restoration)
                }
            }
            let summoned = { (listed: Set<CGWindowID>, consent: ForegroundConsent) async throws(AutomationError) -> StepOutcome in
                try await session.foregroundGrant.permit(process, consent)
                let front = try ProcessSerial.frontPID
                let fronts: AsyncStream<ApplicationSession.Message>? =
                    switch front {
                    case process?: await session.messages()
                    default: nil
                    }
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
                case .failure(let failure): posted.with { $0.observationFailure = AutomationError([$0.observationFailure, failure]) }
                }
            }
            return switch summoning {
            case let summoning?: try await summoned(summoning.listed, summoning.consent)
            case nil: try await posting()
            }
        }
    }
}
