internal import AccessibilityControl
internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import CasePathsCore
internal import Concurrency
internal import Containers
internal import CoreGraphics
internal import Darwin
internal import Encoding
internal import IdentifiedCollections
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct Delivery<Timing: Clock<Duration>>: Sendable {
        private enum Receipts: Sendable {
            case session(AsyncStream<ApplicationSession.EventReceipt>)
            case helper(NotificationStream)
        }

        let execution: Execution<Timing>
        let target: ApplicationSession.ActionTarget
        let foreign: Bool
        let prepared: PlannedStep

        var session: ApplicationSession { execution.session }
        var environment: InputEnvironment<Timing> { execution.environment }

        func outcome(scroll: ScrollArea?, amid changes: AsyncStream<ApplicationSession.Message>) async throws(AutomationError) -> StepOutcome {
            let (confirmed, route): (StepOutcome, InputRoute?) =
                switch prepared.plan {
                case .posting(let entry, let inputs, let readBack): (try await navigated(inputs, along: entry, readBack), nil)
                case .pressing(let read, let readBack): (try await press(read, readBack: readBack), .accessibility)
                case .proven(.accepted, let route): (await acceptedOutcome(amid: changes), route)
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
                outcome.frame = prepared.frame
                outcome.route = outcome.route ?? route
                outcome.tried = prepared.tried + outcome.tried
                outcome.observationFailure = AutomationError([prepared.observationFailure, outcome.observationFailure, report?.failure])
                outcome.activation = outcome.activation ?? prepared.activation
                outcome.scrolled = report?.success ?? prepared.revealed
                outcome.resolved = prepared.resolution
                outcome.openedContainer = prepared.openedContainer
                outcome.restored = AutomationError([prepared.restored, outcome.restored])
            }
        }

        // --- [ACCESSIBILITY_ACTIONS]

        private func press(_ read: ElementSnapshot<Element>, readBack: ReadBack?) async throws(AutomationError) -> StepOutcome {
            let process = execution.process
            let windowID = execution.routes.contains(.focused) ? target.window ?? prepared.window ?? execution.records.first { $0.isDocumentWindow(of: process) }?.id : nil
            let activation: InputRoute.WindowActivation? =
                switch try windowID.flatMap(execution.record) {
                case let window? where !window.isTransientSurface && window.serves(process):
                    try ProcessSerial.frontPID == process ? nil : InputRoute.activation(for: window, receiving: window.ownerPID, host: session.instance.process)
                default: nil
                }

            let activated = try await InputRoute.withActivation(
                activation, on: InputRoute.Host(session.connection, clock: environment.clock), onActivated: activateAndPromote,
                { () async throws(AutomationError) -> StepOutcome in
                    let changes = session.channels.live.stream()
                    let uncertain =
                        switch await AutomationError.failure(of: { () async throws(AutomationError) in try await session.press(read.id, action: .press) }) {
                        case nil: false
                        case .unansweredMayHaveRun?: true
                        case let failure?: throw failure
                        }
                    switch readBack {
                    case let readBack?: return await confirmAccessibility(readBack, seeing: changes, uncertain: uncertain)
                    case nil: break
                    }
                    let changed = await Result { () async throws(AccessibilityError) in try await read.changedAfterPress() }
                    switch changed {
                    case .success(true): return StepOutcome(proof: .value, tried: uncertain ? [.accessibility(.unansweredMayHaveRun)] : [])
                    default:
                        let observed = await uncertain ? confirmAccessibility(.change, seeing: changes, uncertain: true) : acceptedOutcome(amid: changes)
                        return observed.with { $0.observationFailure = AutomationError([$0.observationFailure, changed.failure.map(AutomationError.init)]) }
                    }
                })
            return try activated.value.mapError { $0.adding([activated.closed]) }.get().with { updated in updated.restored = AutomationError([updated.restored, activated.closed]) }
        }

        // --- [INPUT_EVENTS]

        private func navigated(_ inputs: [Input<Sample>], along entry: CGWindowID, _ readBack: ReadBack) async throws(AutomationError) -> StepOutcome {
            do throws(AutomationError) { return try await deliver(inputs, along: entry, readBack) } catch { throw await prepared.owned.cancelled(after: error) }
        }

        private func deliver(_ inputs: [Input<Sample>], along entry: CGWindowID, _ readBack: ReadBack) async throws(AutomationError) -> StepOutcome {
            let held = prepared.held
            try environment.requireFree(inputs)
            let (step, allowed) = (execution.step, execution.routes)
            let barred: Bool
            switch held?.window.id ?? prepared.window {
            case let number? where foreign:
                let candidate = try AutomationError.catching { try session.connection.windows(.ids([number]), reading: [.spaces]) }
                barred = try InstanceState.Window.listed(in: session.connection, among: candidate).contains(where: \.statusBar)
            default: barred = false
            }
            let process = execution.process
            let receiver = try AutomationError.require(held != nil ? held?.window : execution.record(entry), or: .absent)
            let destinationID = target.window ?? entry
            let destination = try held != nil ? nil : destinationID == entry ? receiver : execution.record(destinationID)
            let keyboard = held == nil && inputs.contains { $0.contact.isKeyboard }
            let pointer = inputs.first { $0.contact.button != nil }
            let related = receiver.serves(process)
            let route: InputRoute
            switch held {
            case let held?: route = held.route
            case nil where related && !receiver.isTransientSurface && destination?.isTransientSurface != true && allowed.contains(.focused):
                let background = try ProcessSerial.frontPID != process
                let promoting = step.from == .focused || prepared.needsPromotion || step.from != .window && background && (keyboard || pointer != nil)
                route = promoting ? .focused(number: entry) : .window(number: entry)
            case nil: route = .window(number: entry)
            }
            let receiving = related || (barred && route.kind == .window && (held != nil || route.number == destinationID))
            try AutomationError.require(allowed.contains(route.kind) && receiving, .undelivered(routes: prepared.tried))
            let keyboardWindow = try keyboard ? AutomationError.require(destination, or: .notOpen(nearest: nil)) : nil
            let activation: InputRoute.WindowActivation? =
                switch (route, held) {
                case (.focused, nil): try InputRoute.activation(for: destination ?? receiver, receiving: receiver.ownerPID, host: session.instance.process)
                default: nil
                }
            let pointed = held == nil ? pointer?.path.first : nil
            let under: WindowLanding? =
                switch pointed {
                case nil: nil
                case let pointed?: try await execution.landing(holding: pointed, among: prepared.landing.map { landing in [landing.number] } ?? [])
                }
            let pressed: PressSurface? =
                switch (under, pointed) {
                case (let under?, let pointed?) where pointer?.pacing.edge != .up:
                    try await PressSurface.inspect(windows: Set([under.number, under.host].compactMap(\.self)), under: under.element, at: pointed.point, in: session)
                default: nil
                }
            try AutomationError.require(pressed?.startsWindowSession(within: environment.policy.resizeMargin) != true, .startsWindowDrag)
            switch (pointed, prepared.landing, under) {
            case (_?, _?, nil): throw AutomationError.notOpen(nearest: nil)
            case (_?, let landing?, let under?)
            where under.number != landing.number || under.owner != landing.owner || !landing.frame.edgesMatch(under.frame, within: environment.policy.landingTolerance):
                throw AutomationError.notOpen(nearest: nil)
            case (nil, _, _), (_, nil, _), (_?, _?, _?): ()
            }
            let hosted = { () throws(AutomationError) -> Set<CGWindowID> in
                let rows = try InstanceState.Window.listed(in: session.connection, reading: [], where: \.onScreen)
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
            let focus = keyboardWindow.flatMap { _ in prepared.focus }
            let preparedFocus = prepared.needsPromotion || focus?.selection != nil
            let dropping = pointer.map { $0.pacing.edge != .down && ($0.path.count > 1 || held != nil) } == true
            let receivedEvent = Atomic<Int>(0)
            var baseline:
                (
                    events: AsyncStream<ApplicationSession.Message>?, shot: Result<(source: Capture.Source, first: CGImage, second: CGImage), AutomationError>?,
                    text: Result<TextState?, AutomationError>?, valued: AsyncStream<Void>?, notices: AsyncStream<DragNotice>?
                )?
            @Sendable func requireFocus() async throws(AutomationError) {
                switch keyboardWindow {
                case let host?: try await requireKeyboardWindow(host, receiving: receiver, through: route.kind)
                case nil: ()
                }
                switch focus {
                case let focus? where try await !focus.element.acceptsKeyboardFocus(within: session.policy.limits.lineage): throw .readBack(nil)
                default: break
                }
            }
            func observe() async throws(AutomationError) {
                switch focus {
                case let focus?: try await requireKeyboardFocus(focus.element)
                case nil: ()
                }
                let shot: Result<(source: Capture.Source, first: CGImage, second: CGImage), AutomationError>? =
                    switch drawing {
                    case let source?: await Result { () async throws(AutomationError) in (source, try await session.still(source), try await session.still(source)) }
                    case nil: nil
                    }
                let before: Result<TextState?, AutomationError>? = typing && readBack.change != nil ? await textState() : nil
                try await requireFocus()
                try await AutomationError.catching {
                    switch (focus?.element, focus?.selection) {
                    case (let element?, let selection?) where try await !element.selectionMatches(selection): throw AutomationError.readBack(nil)
                    default: ()
                    }
                }
                let events: AsyncStream<ApplicationSession.Message>? =
                    switch readBack {
                    case .value, .change: session.channels.live.stream()
                    case .position, .pixels, .posting: nil
                    }
                let valued = readBack.position.map { _ in session.channels.notices(of: .valueChanged) }
                let notices = dropping ? session.channels.dragNotices.stream() : nil
                baseline = (events, shot, before, valued, notices)
            }
            let owner: ProcessInstance =
                switch held {
                case let held?: held.receiver
                case nil where receiver.ownerPID == process: session.instance.process
                case nil: try AutomationError.catching { try ProcessInstance(of: receiver.ownerPID) }
                }
            let registration = await Result { () async throws(AutomationError) -> Receipts? in
                try await owner == session.instance.process ? session.eventReports().map(Receipts.session) : helperReports(from: owner).map(Receipts.helper)
            }
            let reports = registration.success.flatMap(\.self)
            defer {
                switch reports {
                case .helper(let stream): await stream.close()
                case .session, nil: ()
                }
            }
            try AutomationError.checkCancellation()
            let host = InputRoute.Host(session.connection, clock: environment.clock)
            let besides = environment.heldKeys(besides: held)
            let delivery = try await environment.timeline(for: inputs, releasing: held)
            let partials = delivery.partials
            let posted = try await route.post(
                consume delivery, for: process, on: host, clock: environment.clock, expected: (receiver, owner), ending: held?.release, besides: besides, activation: activation,
                landing: prepared.landing.flatMap { $0.number == route.number ? ($0.owner, $0.frame, environment.policy.landingTolerance) : nil }, onActivated: activateAndPromote,
                beforePrimaryInput: observe, beforeStroke: requireFocus,
                matching: { proving async throws(AutomationError) in
                    let arrival = Deferred<Bool, AutomationError>()
                    async let receipt = { () async -> Result<Bool, AutomationError> in
                        let status = await Result { () async throws(AutomationError) in
                            try await received(proving, by: owner, reports: reports) { index in receivedEvent.max(index, ordering: .relaxed) }
                        }
                        arrival.resolve(with: status)
                        return status
                    }()
                    let before = baseline
                    let result = await answered(by: before?.notices, through: route.kind) { () async throws(AutomationError) in
                        try await confirm(
                            readBack, through: route.kind, seeing: before?.events ?? AsyncStream { $0.finish() }, valued: before?.valued, shot: before?.shot?.success,
                            textCheck: before?.text?.success.flatMap(\.self), ignoringFocusAndSelection: preparedFocus
                        ) { await arrival.outcome() == .success(true) }
                    }
                    return await (result, receipt)
                },
                onPosted: { release, window, process in
                    let contacts =
                        release.map { release in
                            partials.map { partial in
                                (
                                    partial.contact,
                                    HeldContact(
                                        contact: partial.contact, stroke: partial.stroke, modifiers: partial.modifiers, target: execution.step.aimed, host: target.window ?? receiver.id,
                                        clickState: partial.clickState, route: route, window: window, receiver: process, release: release)
                                )
                            }
                        } ?? []
                    environment.held.withLock { $0.merge(contacts) { _, current in current } }
                })
            environment.settle(posted.posted > 0 ? held : nil)
            func failed(_ failure: AutomationError) -> StepOutcome { StepOutcome(proof: .unanswered, tried: [.init(route: route.kind, failure: failure)]) }
            let (confirmed, arrival): (StepOutcome, Result<Bool, AutomationError>?) =
                switch posted.proof {
                case .failure(let error): (failed(error), nil)
                case .success((.failure(let error), let receipt)): (StepOutcome(proof: .unanswered, observationFailure: error), receipt)
                case .success((.success(let outcome), let receipt)): (outcome, receipt)
                }
            let index = receivedEvent.load(ordering: .relaxed)
            let receipt = StepOutcome.InputDelivery(
                posted: posted.posted, processReceipt: arrival == .success(true), receivedEvent: index > 0 ? index : nil, uncertain: arrival == .failure(.unansweredMayHaveRun))
            let outcome = confirmed.with { outcome in
                outcome.proof = outcome.proof == .posted && receipt.processReceipt ? .delivered : outcome.proof
                outcome.route = route
                outcome.inputDelivery = receipt
                outcome.observationFailure = AutomationError([outcome.observationFailure, baseline?.shot?.failure, baseline?.text?.failure, registration.failure, arrival?.failure])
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

        private func helperReports(from owner: ProcessInstance) async throws(AutomationError) -> NotificationStream? {
            try await AutomationError.catching {
                let asked = session.accessibility.currentInstant()
                let isSupported = try await session.accessibility.application(owner).access(startingAt: asked) { raw throws(AccessibilityError) in
                    try ApplicationSession.EventReceipt.supported(raw.observation(of: .supportsEventProcessedNotification))
                }
                do throws(AccessibilityError) { return try await isSupported ? session.accessibility.worker(for: owner).notifications(for: [.eventProcessed], startingAt: asked) : nil } catch
                    where error.cause == .accessibility(.init(.notificationUnsupported))
                { return nil }
            }
        }

        private func received(
            _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?, by owner: ProcessInstance, reports: Receipts?, record: @escaping @Sendable (Int) -> Void
        ) async throws(AutomationError) -> Bool {
            switch (proving, reports) {
            case (let proof?, let reports?):
                @Sendable func matches(_ event: ApplicationSession.EventReceipt) -> Bool {
                    switch event.userData {
                    case proof.userData where event.stateID == proof.stateID:
                        record(Int(event.userData - proof.userData.lowerBound) + 1)
                        return event.userData == proof.userData.upperBound
                    default: return false
                    }
                }
                let received = try await Task.withDeadline(in: session.policy.timing.messaging, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                    switch reports {
                    case .helper(let helper):
                        try await AutomationError.catching { try await helper.compactMap { ApplicationSession.EventReceipt.decode($0.fields, from: getpid()) }.contains(where: matches) }
                    case .session(let events): await events.contains(where: matches)
                    }
                }
                try AutomationError.require(received == true || !Task.isCancelled, .cancelled)
                let isReceived = try AutomationError.require(received, or: .unansweredMayHaveRun)
                try AutomationError.require(isReceived || !owner.hasExited, .system(.noSuchProcess))
                return isReceived
            default: return false
            }
        }
    }
}
