internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import ConcurrencyExtras
internal import Containers
internal import CoreGraphics
internal import Darwin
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
        private final class InputEvidence: Sendable {
            let before = Mutex<
                (
                    events: AsyncStream<ApplicationSession.Message>, shot: Result<(source: Capture.Source, first: CGImage, second: CGImage), AutomationError>?,
                    text: Result<TextState?, AutomationError>?
                )?
            >(nil)
            let receivedEvent = Mutex<Int?>(nil)
        }

        let execution: Execution<Timing>
        let target: ApplicationSession.ActionTarget
        let foreign: Bool

        var session: ApplicationSession { execution.session }
        var environment: InputEnvironment<Timing> { execution.environment }

        func outcome(of prepared: PreparedStep, scroll: ScrollArea?, amid changes: AsyncStream<ApplicationSession.Message>) async throws(AutomationError) -> StepOutcome {
            let (confirmed, route): (StepOutcome, InputRoute?) =
                switch prepared.planned.plan {
                case .posting(let entry, let inputs, let readBack): (try await navigated(inputs, along: entry, readBack, prepared), nil)
                case .pressing(let element, let action, let readBack, let expectation):
                    (try await press(element, action: action, readBack: readBack, expectation: expectation, prepared: prepared), .accessibility)
                case .proven(.accepted, let route): (await acceptedOutcome(activation: prepared.activation, amid: changes), route)
                case .proven(let proof, let route): (.init(proof: proof), route)
                case .answered(let readBack): (await confirmAccessibility(readBack, seeing: changes), .accessibility)
                case .uncertain(let readBack): (await confirmAccessibility(readBack, seeing: changes, uncertain: true), .accessibility)
                case .opening: (.init(proof: .change), .accessibility)
                }
            let report: Result<StepOutcome.Scrolled, AutomationError>?
            switch (scroll, confirmed.proof) {
            case (let area?, .value), (let area?, .scrollLimit):
                await session.invalidate(window: area.host ?? area.window)
                report = await Result { () async throws(AutomationError) in try await area.report(within: environment.policy.rowSearchBudget) }
            default: report = nil
            }
            return confirmed.with { outcome in
                outcome.frame = prepared.planned.frame
                outcome.route = outcome.route ?? route
                outcome.tried = prepared.planned.tried + outcome.tried
                outcome.observationFailure = AutomationError([prepared.planned.observationFailure, outcome.observationFailure, report?.failure])
                outcome.activation = outcome.activation ?? prepared.activation
                outcome.scrolled = report?.success ?? prepared.revealed
                outcome.resolved = prepared.resolution
                outcome.openedContainer = prepared.openedContainer
                outcome.restored = AutomationError([prepared.planned.restored, outcome.restored])
            }
        }

        private func record(_ number: CGWindowID) throws(AutomationError) -> WindowRecord? {
            try AutomationError.catching { try execution.records[id: number] ?? session.connection.window(id: number, reading: []) }
        }

        private func navigated(_ inputs: [Input<Sample>], along entry: CGWindowID, _ readBack: ReadBack, _ prepared: PreparedStep) async throws(AutomationError) -> StepOutcome {
            do throws(AutomationError) { return try await deliver(inputs, along: entry, readBack, prepared) } catch { throw await prepared.planned.owned.cancelled(after: error) }
        }

        // --- [ACCESSIBILITY_ACTIONS]

        private func press(_ element: Element, action: NSAccessibility.Action, readBack: ReadBack?, expectation: PressExpectation, prepared: PreparedStep) async throws(AutomationError) -> StepOutcome
        {
            let process = execution.process
            let front = try ProcessSerial.frontPID
            let windowID = target.window ?? prepared.planned.window ?? execution.records.first { row in row.isDocumentWindow(of: process) }?.id
            let activation: InputRoute.WindowActivation? =
                switch try windowID.flatMap(record) {
                case let window? where front != process && execution.routes.contains(.focused) && !window.isTransientSurface && window.serves(process):
                    try InputRoute.activation(for: window, receiving: window.ownerPID, host: session.instance.process)
                default: nil
                }

            let activated = try await InputRoute.withActivation(
                activation, on: InputRoute.Host(session.connection, clock: environment.clock), onActivated: activateAndPromote,
                { () async throws(AutomationError) -> StepOutcome in
                    let changes = session.channels.live.stream()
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
            return try activated.value.mapError { $0.adding([activated.closed]) }.get().with { updated in updated.restored = AutomationError([updated.restored, activated.closed]) }
        }

        private func eventReports(for owner: ProcessInstance) async -> (reports: AsyncStream<ApplicationSession.EventReceipt>?, helper: NotificationStream?, failure: AutomationError?) {
            do throws(AutomationError) {
                let isHost = owner == session.instance.process
                return (try await isHost ? session.eventReports() : nil, try await isHost ? nil : helperReports(from: owner), nil)
            } catch { return (nil, nil, error) }
        }

        private func helperReports(from owner: ProcessInstance) async throws(AutomationError) -> NotificationStream? {
            try await AutomationError.catching {
                let asked = session.accessibility.currentInstant()
                let isSupported = try await session.accessibility.application(owner).access(startingAt: asked) { raw throws(AccessibilityError) in
                    try ApplicationSession.EventReceipt.supported(raw.observation(of: .supportsEventProcessedNotification))
                }
                return try await isSupported ? session.accessibility.worker(for: owner).notifications(for: [.eventProcessed], startingAt: asked) : nil
            }
        }

        private func received(
            _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?, by owner: ProcessInstance, reports: AsyncStream<ApplicationSession.EventReceipt>?, helper: NotificationStream?,
            evidence: InputEvidence
        ) async throws(AutomationError) -> Bool {
            switch proving {
            case let proof? where reports != nil || helper != nil:
                @Sendable func matches(_ event: ApplicationSession.EventReceipt) -> Bool {
                    let isMatching = event.stateID == proof.stateID && proof.userData.contains(event.userData)
                    let index = isMatching ? Int(event.userData - proof.userData.lowerBound) + 1 : nil
                    evidence.receivedEvent.withLock { latest in latest = [latest, index].compactMap(\.self).max() }
                    return isMatching && event.userData == proof.userData.upperBound
                }
                let received = try await Task.withDeadline(in: session.policy.timing.messaging, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                    switch helper {
                    case let helper?: try await AutomationError.catching { try await helper.compactMap { ApplicationSession.EventReceipt.decode($0.fields, from: getpid()) }.contains(where: matches) }
                    case nil: await reports?.contains(where: matches) == true
                    }
                }
                try AutomationError.require(received == true || !Task.isCancelled, .cancelled)
                let isReceived = try AutomationError.require(received, or: .unansweredMayHaveRun)
                try AutomationError.require(isReceived || !owner.hasExited, .system(.noSuchProcess))
                return isReceived
            default: return false
            }
        }

        // --- [INPUT_EVENTS]

        private func deliver(_ inputs: [Input<Sample>], along entry: CGWindowID, _ readBack: ReadBack, _ prepared: PreparedStep) async throws(AutomationError) -> StepOutcome {
            let held = prepared.held
            try environment.requireFree(inputs)
            let (step, allowed) = (execution.step, execution.routes)
            let barred = try foreign ? InstanceState.Window.listed(in: session.connection, where: \.statusBar).contains { bar in bar.number == held?.window.id ?? prepared.planned.window } : false
            let process = execution.process
            let drawn: WindowRecord? =
                switch held {
                case let held?: held.window
                case nil: try record(entry)
                }
            let receiver = try AutomationError.require(drawn, or: .absent)
            let host = target.window ?? entry
            let destination = try held != nil ? nil : host == entry ? receiver : record(host)
            let keyboard = held == nil && inputs.contains { $0.contact.isKeyboard }
            let related = receiver.serves(process)
            let route: InputRoute
            switch held {
            case let held?: route = held.route
            case nil where related && !receiver.isTransientSurface && destination?.isTransientSurface != true && allowed.contains(.focused):
                let background = try ProcessSerial.frontPID != process
                let promoting = step.from == .focused || prepared.planned.needsPromotion || step.from != .window && background && (keyboard || inputs.contains { $0.contact.button != nil })
                route = promoting ? .focused(number: entry) : .window(number: entry)
            case nil: route = .window(number: entry)
            }
            let receiving = related || (barred && route.kind == .window && (held != nil || route.number == host))
            try AutomationError.require(allowed.contains(route.kind) && receiving, .undelivered(routes: prepared.planned.tried))
            let keyboardWindow = try keyboard ? AutomationError.require(destination, or: .notOpen(nearest: nil)) : nil
            let activation: InputRoute.WindowActivation? =
                switch (route, held) {
                case (.focused, nil): try InputRoute.activation(for: destination ?? receiver, receiving: receiver.ownerPID, host: session.instance.process)
                default: nil
                }
            return try await attempt(route, inputs, readBack, prepared, receiver: receiver, keyboardWindow: keyboardWindow, activation: activation, barred: barred)
        }

        private func attempt(
            _ route: InputRoute, _ inputs: [Input<Sample>], _ readBack: ReadBack, _ prepared: PreparedStep, receiver: WindowRecord, keyboardWindow: WindowRecord?,
            activation: InputRoute.WindowActivation?, barred: Bool
        ) async throws(AutomationError) -> StepOutcome {
            let process = execution.process
            let held = prepared.held
            let pointer = inputs.first { $0.contact.button != nil }
            let pointed = held == nil ? pointer?.path.first : nil
            let under: WindowLanding? =
                switch pointed {
                case nil: nil
                case let pointed?:
                    try await execution.landing(holding: pointed, among: prepared.landing.map { landing in [landing.number] } ?? [])
                }
            let pressed: PressSurface? =
                switch (pointer?.pacing.edge == .up ? nil : under, pointed) {
                case (let under?, let pointed?):
                    try await PressSurface.inspect(windows: Set([under.number, under.host].compactMap(\.self)), under: under.element, at: pointed.point, in: session)
                case (nil, _), (_, nil): nil
                }
            switch pressed {
            case let surface? where surface.startsWindowSession(within: environment.policy.resizeMargin): throw AutomationError.startsWindowDrag
            case .some, nil: ()
            }
            let resolved = inputs.map { input in held.map { held in Input(input.contact, along: input.path, modifiers: held.modifiers, pacing: input.pacing) } ?? input }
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
            let drawing: Capture.Source?
            switch (readBack, barred, environment.policy.observations.contains(.pixels)) {
            case (.change, false, true), (.pixels, false, true):
                let pictured: ElementReference? =
                    switch target.control {
                    case .bound: target.control
                    case .control, nil: await session.pictured(target.control, in: target.window).map(ElementReference.control)
                    }
                drawing = pictured.map { ref in .element(ref: ref) } ?? target.window.map { number in .windows(numbers: [number]) }
            default: drawing = nil
            }
            let summoning: (listed: Set<CGWindowID>, fronts: AsyncStream<ApplicationSession.Message>?)?
            switch environment.policy.foreground {
            case let consent? where readBack.change != nil && barred:
                let listed = try hosted()
                try await session.foregroundGrant.permit(session.instance, consent)
                let fronts = try ProcessSerial.frontPID == process ? await session.messages() : nil
                summoning = (listed, fronts)
            default: summoning = nil
            }
            let typing = inputs.contains { input in input.contact.key != nil || input.contact.text != nil }
            let focus = keyboardWindow.flatMap { _ in prepared.planned.focus }
            let preparedFocus = prepared.planned.needsPromotion || focus?.selection != nil
            let evidence = InputEvidence()
            @Sendable func requireFocus() async throws(AutomationError) {
                switch keyboardWindow {
                case let host?: try await requireKeyboardWindow(host, receiving: receiver, through: route.kind)
                case nil: return
                }
                switch focus {
                case let focus? where try await !focus.element.acceptsKeyboardFocus(within: session.policy.limits.lineage): throw .readBack(nil)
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
                let before: Result<TextState?, AutomationError>? =
                    typing && readBack.change != nil ? await textState() : nil
                try await requireFocus()
                try await AutomationError.catching {
                    switch (focus?.element, focus?.selection) {
                    case (let element?, let selection?) where try await !element.selectionMatches(selection): throw AutomationError.readBack(nil)
                    default: ()
                    }
                }
                let events = session.channels.live.stream()
                evidence.before.withLock { $0 = (events, shot, before) }
            }
            let owner: ProcessInstance =
                switch held {
                case let held?: held.receiver
                case nil where receiver.ownerPID == process: session.instance.process
                case nil: try AutomationError.catching { try ProcessInstance(of: receiver.ownerPID) }
                }
            let (reports, helper, registration) = await eventReports(for: owner)
            defer { await helper?.close() }
            let valued = readBack.position.map { _ in session.channels.notices(of: .valueChanged) }
            let dropping = pointer.map { $0.pacing.edge != .down && ($0.path.count > 1 || held != nil) } == true
            let notices = dropping ? session.channels.dragNotices.stream() : nil
            let host = InputRoute.Host(session.connection, clock: environment.clock)
            let besides = environment.heldKeys(besides: held)
            let delivery = try await environment.timeline(for: resolved, clickState: held?.clickState ?? 1, releasing: held)
            let partials = delivery.partials
            let posted = try await route.post(
                consume delivery, for: process, on: host, clock: environment.clock, expected: (receiver, owner), ending: held?.release, besides: besides, activation: activation,
                landing: prepared.landing.flatMap { $0.number == route.number ? ($0.owner, $0.frame, environment.policy.landingTolerance) : nil }, onActivated: activateAndPromote,
                beforePrimaryInput: observe, beforeStroke: requireFocus,
                matching: { proving async throws(AutomationError) in
                    let arrival = Deferred<Bool, AutomationError>()
                    async let receipt = { () async -> Result<Bool, AutomationError> in
                        let status = await Result { () async throws(AutomationError) in try await received(proving, by: owner, reports: reports, helper: helper, evidence: evidence) }
                        arrival.resolve(with: status)
                        return status
                    }()
                    let result = await Result { () async throws(AutomationError) in
                        try await answered(by: notices) { () async throws(AutomationError) in
                            let before = evidence.before.withLock(\.self)
                            return try await confirm(
                                readBack, through: route.kind, seeing: before?.events ?? .finished, valued: valued, shot: try? before?.shot?.get(), textCheck: try? before?.text?.get(),
                                ignoringFocusAndSelection: preparedFocus
                            ) { await arrival.outcome() == .success(true) }
                        }
                    }
                    return await (result, receipt)
                }, onPosted: { release, window, process in
                    let contacts = release.map { release in
                        partials.map { partial in
                            HeldContact(
                                contact: partial.contact, stroke: partial.stroke, modifiers: partial.modifiers, target: execution.step.aimed, host: target.window ?? receiver.id, clickState: partial.clickState,
                                route: route, window: window, receiver: process, release: release)
                        }
                    }
                    environment.held.withLock { held in contacts?.forEach { contact in held[contact.contact] = contact } }
                })
            environment.settle(posted.posted > 0 ? held : nil)
            func failed(_ failure: AutomationError) -> StepOutcome { StepOutcome(proof: .unanswered, tried: [.init(route: route.kind, failure: failure)]) }
            let (confirmed, arrival): (StepOutcome, Result<Bool, AutomationError>?) =
                switch posted.proof {
                case .failure(let error): (failed(error), nil)
                case .success((.failure(.dropRefused), let receipt)): (failed(.dropRefused), receipt)
                case .success((.failure(let error), let receipt)): (StepOutcome(proof: .unanswered, observationFailure: error), receipt)
                case .success((.success(let outcome), let receipt)): (outcome, receipt)
                }
            let receipt = StepOutcome.InputDelivery(
                posted: posted.posted, processReceipt: arrival == .success(true), receivedEvent: evidence.receivedEvent.withLock(\.self), uncertain: arrival == .failure(.unansweredMayHaveRun))
            let baselineFailure: AutomationError? = evidence.before.withLock { sample in
                let shotFailure = sample?.shot.flatMap { shot in shot.map { _ in () }.failure }
                return AutomationError([shotFailure, sample?.text?.failure])
            }
            let outcome = confirmed.with { outcome in
                outcome.proof = outcome.proof == .posted && receipt.processReceipt ? .delivered : outcome.proof
                outcome.route = route
                outcome.inputDelivery = receipt
                outcome.observationFailure = AutomationError([outcome.observationFailure, baselineFailure, registration, arrival?.failure])
                outcome.restored = AutomationError([outcome.restored, posted.restored])
            }
            switch summoning {
            case nil: return outcome
            case (let listed, let fronts)?:
                do throws(AutomationError) {
                    let shown = try hosted()
                    let isReceding = shown.isStrictSubset(of: listed)
                    let receded: Bool? =
                        switch fronts {
                        case let fronts? where isReceding:
                            try await session.policy.next({ message in message.signal?.frontmost == false ? true : nil }, in: fronts, clock: environment.clock).flatMap(\.self)
                        case .some, nil: nil
                        }
                    let activation: ApplicationSession.ActivationState? =
                        switch receded {
                        case .some: .restored(back: true)
                        case nil: try (shown != listed ? ProcessSerial.frontPID : nil) == process ? .foreground : nil
                        }
                    return outcome.with { $0.activation = activation }
                } catch { return outcome.with { $0.observationFailure = AutomationError([$0.observationFailure, error]) } }
            }
        }
    }
}
