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
internal import OrderedCollections
internal import Processes
internal import Synchronization
internal import System
internal import WindowServer

// --- [TYPES] ---------------------------------------------------------------------------

extension ActionStep {
    struct Delivery<Timing: Clock<Duration>>: Sendable {
        private enum EventNotifications: Sendable {
            case session(AsyncStream<ApplicationSession.ProcessedEvent>)
            case helper(NotificationStream<AXElementHandle>)

            func contains(where matches: @escaping @Sendable (ApplicationSession.ProcessedEvent) -> Bool) async throws(any Error) -> Bool {
                switch self {
                case .session(let events): await events.contains(where: matches)
                case .helper(let stream): try await stream.compactMap { notification in ApplicationSession.ProcessedEvent(notification) }.contains(where: matches)
                }
            }

            var owned: NotificationStream<AXElementHandle>? {
                switch self {
                case .session: nil
                case .helper(let stream): stream
                }
            }
        }

        private struct Receiver: Sendable {
            let window: WindowRecord
            let process: ProcessInstance
            let route: InputRoute
            let isStatusBar: Bool
            var activation: InputRoute.WindowActivation?
            var keyboard: KeyboardReceiver?
        }

        private struct KeyboardReceiver: Sendable {
            let host: WindowRecord
            let drawing: WindowRecord
            let route: InputRoute.Kind
            let focus: FocusTarget?

            func verify(in delivery: Delivery) async throws(AutomationError) {
                try await delivery.requireKeyboardWindow(host, receiving: drawing, through: route)
                let isAccepted = try await focus?.element.acceptsKeyboardFocus(within: delivery.session.policy.limits.ancestors)
                try AutomationError.require(isAccepted != false, .readBack(nil))
            }
        }

        private struct Baseline {
            let events: AsyncStream<ApplicationSession.Message>?
            let shot: Result<(source: Capture.Source, first: CGImage, second: CGImage), AutomationError>?
            let text: Result<TextState?, AutomationError>?
            let valueChanges: AsyncStream<Void>?
            let drags: AsyncStream<DragNotification>?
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
            let report = await [.value, .scrollLimit].contains(confirmed.proof) ? scroll?.reported(in: session, within: environment.policy.rowSearchBudget) : nil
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
            let window = try windowID.flatMap(execution.record).flatMap { window in !window.isTransientSurface && window.serves(process) ? window : nil }
            let isFront = try ProcessSerial.frontPID == process
            let activation = try isFront ? nil : window.map { window throws(AutomationError) in try InputRoute.activation(for: window, receiving: window.ownerPID, host: session.instance.process) }
            let activated = try await InputRoute.withActivation(
                activation, on: InputRoute.Host(session.connection, clock: environment.clock), onActivated: activateAndPromote,
                { () async throws(AutomationError) -> StepOutcome in
                    let changes = session.channels.live.stream()
                    let failure = await AutomationError.failure { () async throws(AutomationError) in try await session.press(read.id, action: .press) }
                    let isUncertain = failure == .unansweredMayHaveRun
                    try AutomationError.require(failure == nil || isUncertain, failure ?? .refused)
                    switch readBack {
                    case let readBack?: return await confirmAccessibility(readBack, seeing: changes, uncertain: isUncertain)
                    case nil:
                        let changed = await Result { () async throws(AccessibilityError) in try await read.changedAfterPress() }
                        let observed =
                            await changed == .success(true)
                            ? StepOutcome(proof: .value, tried: isUncertain ? [.accessibility(.unansweredMayHaveRun)] : [])
                            : isUncertain ? confirmAccessibility(.change, seeing: changes, uncertain: true) : acceptedOutcome(amid: changes)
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
            let receiver = try await receiver(of: inputs, along: entry)
            let route = receiver.route.destination
            let showsPixels = environment.policy.observations.contains(.pixels) && !receiver.isStatusBar && (readBack.change != nil || readBack.pixels != nil)
            let drawing = await showsPixels ? drawnSource() : nil
            let statusWindows = try await readBack.change != nil && receiver.isStatusBar ? permitForeground() : nil
            let reportsText = readBack.change != nil && inputs.contains { input in input.contact.key != nil || input.contact.text != nil }
            let isDropping = inputs.contains { input in input.contact.button != nil && input.timing.edge != .down && (input.path.count > 1 || held != nil) }
            let focus = receiver.keyboard?.focus
            let receivedEvent = Atomic<Int>(0)
            var baseline: Baseline?
            @Sendable func requireFocus() async throws(AutomationError) { try await receiver.keyboard?.verify(in: self) }
            func observe() async throws(AutomationError) {
                try await focus?.settle(in: self)
                let shot: Result<(source: Capture.Source, first: CGImage, second: CGImage), AutomationError>? =
                    switch drawing {
                    case let source?: await Result { () async throws(AutomationError) in (source, try await session.still(source), try await session.still(source)) }
                    case nil: nil
                    }
                let text: Result<TextState?, AutomationError>? = await reportsText ? textState() : nil
                try await requireFocus()
                try await focus?.requireSelection()
                baseline = Baseline(
                    events: readBack.change != nil || readBack.value != nil ? session.channels.live.stream() : nil, shot: shot, text: text,
                    valueChanges: readBack.position.map { _ in session.channels.signals(of: .valueChanged) }, drags: isDropping ? session.channels.dragNotifications.stream() : nil)
            }
            let registration = await Result { () async throws(AutomationError) -> EventNotifications? in
                try await receiver.process == session.instance.process
                    ? session.processedEvents().map(EventNotifications.session) : helperNotifications(from: receiver.process).map(EventNotifications.helper)
            }
            let reports = registration.success.flatMap(\.self)
            defer { await reports?.owned?.close() }
            try AutomationError.checkCancellation()
            let host = InputRoute.Host(session.connection, clock: environment.clock)
            let besides = environment.heldKeys(besides: held)
            let delivery = try await environment.timeline(for: inputs, releasing: held)
            let partials = delivery.partials
            let posted = try await receiver.route.post(
                consume delivery, for: execution.process, on: host, clock: environment.clock, expected: (receiver.window, receiver.process), ending: held?.release, besides: besides,
                activation: receiver.activation, windowHit: prepared.windowHit.flatMap { hit in hit.number == route.number ? (hit.owner, hit.frame, environment.policy.windowFrameTolerance) : nil },
                onActivated: activateAndPromote, beforePrimaryInput: observe, beforeStroke: requireFocus,
                matching: { proving async throws(AutomationError) in
                    let arrival = Deferred<Bool, AutomationError>()
                    async let processed = { () async -> Result<Bool, AutomationError> in
                        let status = await Result { () async throws(AutomationError) in
                            try await received(proving, by: receiver.process, reports: reports) { index in receivedEvent.max(index, ordering: .relaxed) }
                        }
                        arrival.resolve(with: status)
                        return status
                    }()
                    let before = baseline
                    let result = await confirmingDrop(reportedBy: before?.drags, through: route.kind) { () async throws(AutomationError) in
                        try await confirm(
                            readBack, through: route.kind, seeing: before?.events ?? AsyncStream { $0.finish() }, valued: before?.valueChanges, shot: before?.shot?.success,
                            textCheck: before?.text?.success.flatMap(\.self), ignoringFocusAndSelection: prepared.needsPromotion || focus?.selection != nil
                        ) { await arrival.outcome() == .success(true) }
                    }
                    return await (result, processed)
                },
                onPosted: { release, window, process in
                    let contacts = release.map { release in
                        partials.map { partial in
                            HeldContact(
                                contact: partial.contact, stroke: partial.stroke, modifiers: partial.modifiers, target: execution.step.element, host: target.window ?? receiver.window.id,
                                clickState: partial.clickState, route: receiver.route, window: window, receiver: process, release: release)
                        }
                    }
                    environment.held.withLock { held in held.merge((contacts ?? []).map { contact in (contact.contact, contact) }) { _, current in current } }
                })
            held?.settle(in: environment, posted: posted.posted)
            let (confirmed, arrival): (StepOutcome, Result<Bool, AutomationError>?) =
                switch posted.proof {
                case .failure(let error): (StepOutcome(proof: .unanswered, tried: [.init(route: route.kind, failure: error)]), nil)
                case .success((.failure(let error), let processed)): (StepOutcome(proof: .unanswered, observationFailure: error), processed)
                case .success((.success(let outcome), let processed)): (outcome, processed)
                }
            let index = receivedEvent.load(ordering: .relaxed)
            let inputDelivery = StepOutcome.InputDelivery(
                posted: posted.posted, processReceipt: arrival == .success(true), receivedEvent: index > 0 ? index : nil, uncertain: arrival == .failure(.unansweredMayHaveRun))
            let activation = await Result { () async throws(AutomationError) in try await foregroundChange(since: statusWindows) }
            return confirmed.with { outcome in
                outcome.proof = outcome.proof == .posted && inputDelivery.processReceipt ? .delivered : outcome.proof
                outcome.route = receiver.route
                outcome.inputDelivery = inputDelivery
                outcome.activation = activation.success ?? outcome.activation
                outcome.observationFailure = AutomationError([outcome.observationFailure, baseline?.shot?.failure, baseline?.text?.failure, registration.failure, arrival?.failure, activation.failure])
                outcome.restored = AutomationError([outcome.restored, posted.restored])
            }
        }

        // --- [RECEIVER]

        private func receiver(of inputs: [Input<Sample>], along entry: CGWindowID) async throws(AutomationError) -> Receiver {
            let (process, routes) = (execution.process, execution.routes)
            switch prepared.held {
            case let held?:
                let isStatusBar = try isStatusBar(held.window.id)
                let kind = held.route.destination.kind
                let receives = held.window.serves(process) || isStatusBar && kind == .window
                try AutomationError.require(routes.contains(kind) && receives, .undelivered(routes: prepared.tried))
                return Receiver(window: held.window, process: held.receiver, route: held.route, isStatusBar: isStatusBar)
            case nil:
                let isStatusBar = try isStatusBar(prepared.window)
                let window = try AutomationError.require(execution.record(entry), or: .absent)
                let number = target.window ?? entry
                let host = try number == entry ? window : execution.record(number)
                let isTyping = inputs.contains(where: \.contact.isKeyboard)
                let press = inputs.first { input in input.contact.button != nil }
                let serves = window.serves(process)
                let isBackground = try ProcessSerial.frontPID != process
                let canPromote = serves && !window.isTransientSurface && host?.isTransientSurface != true && routes.contains(.focused)
                let needsPromotion = execution.step.from == .focused || prepared.needsPromotion || execution.step.from != .window && isBackground && (isTyping || press != nil)
                let route: InputRoute = canPromote && needsPromotion ? .focused(number: entry) : .window(number: entry)
                let kind = route.destination.kind
                try AutomationError.require(routes.contains(kind) && (serves || isStatusBar && kind == .window && entry == number), .undelivered(routes: prepared.tried))
                let typed = try isTyping ? AutomationError.require(host, or: .notOpen(nearest: nil)) : nil
                let activation = try kind == .focused ? InputRoute.activation(for: host ?? window, receiving: window.ownerPID, host: session.instance.process) : nil
                try await requirePressable(press)
                let owner = try window.ownerPID == process ? session.instance.process : AutomationError.catching { try ProcessInstance(of: window.ownerPID) }
                return Receiver(
                    window: window, process: owner, route: route, isStatusBar: isStatusBar, activation: activation,
                    keyboard: typed.map { host in KeyboardReceiver(host: host, drawing: window, route: kind, focus: prepared.focus) })
            }
        }

        private func isStatusBar(_ window: CGWindowID?) throws(AutomationError) -> Bool {
            switch (foreign, window) {
            case (true, let number?):
                let candidates = try AutomationError.catching { try session.connection.windows(.ids([number]), reading: [.spaces]) }
                return try InstanceState.Window.listed(in: session.connection, among: candidates).contains(where: \.statusBar)
            case (false, _), (_, nil): return false
            }
        }

        private func requirePressable(_ press: Input<Sample>?) async throws(AutomationError) {
            let point = press?.path.first
            let hit: WindowHit? =
                switch point {
                case let point?: try await execution.hitTest(at: point, among: prepared.windowHit.map { expected in [expected.number] } ?? [])
                case nil: nil
                }
            let surface: PressSurface? =
                switch (hit, point) {
                case (let hit?, let point?) where press?.timing.edge != .up:
                    try await PressSurface.inspect(windows: Set([hit.number, hit.host].compactMap(\.self)), under: hit.element, at: point.point, in: session)
                case (.some, .some), (nil, _), (_, nil): nil
                }
            try AutomationError.require(surface?.startsWindowSession(within: environment.policy.resizeMargin) != true, .startsWindowDrag)
            let isExpected = prepared.windowHit.map { expected in
                hit.map { hit in hit.number == expected.number && hit.owner == expected.owner && expected.frame.edgesMatch(hit.frame, within: environment.policy.windowFrameTolerance) } == true
            }
            try AutomationError.require(point == nil || isExpected != false, .notOpen(nearest: nil))
        }

        // --- [EVIDENCE]

        private func drawnSource() async -> Capture.Source? {
            let control: ElementReference? =
                switch target.control {
                case .bound: target.control
                case .control, nil: await session.pictured(target.control, in: target.window).map(ElementReference.control)
                }
            return control.map { ref in .element(ref: ref) } ?? target.window.map { number in .windows(numbers: [number]) }
        }

        private func presentedWindows() throws(AutomationError) -> Set<CGWindowID> {
            let rows = try InstanceState.Window.listed(in: session.connection, reading: [], where: \.onScreen)
            let served = try InstanceState.Window.servers(among: rows, for: execution.process)
            return Set(rows.lazy.filter { row in served.contains(row.owner) }.map(\.number))
        }

        private func permitForeground() async throws(AutomationError) -> (listed: Set<CGWindowID>, fronts: AsyncStream<ApplicationSession.Message>?)? {
            switch environment.policy.foreground {
            case nil: return nil
            case let consent?:
                let listed = try presentedWindows()
                try await session.foregroundPermit.permit([session.instance], with: consent)
                return (listed, try await ProcessSerial.frontPID == execution.process ? session.messages() : nil)
            }
        }

        private func foregroundChange(since before: (listed: Set<CGWindowID>, fronts: AsyncStream<ApplicationSession.Message>?)?) async throws(AutomationError) -> ApplicationSession.ActivationState? {
            let shown = try before == nil ? [] : presentedWindows()
            switch before {
            case nil: return nil
            case (let listed, let fronts?)? where shown.isStrictSubset(of: listed):
                let receded = try await session.policy.next({ message in message.signal?.frontmost == false ? true : nil }, in: fronts, clock: environment.clock)
                return receded == nil ? try frontActivation(shown != listed) : .restored(back: true)
            case (let listed, _)?: return try frontActivation(shown != listed)
            }
        }

        private func frontActivation(_ isChanged: Bool) throws(AutomationError) -> ApplicationSession.ActivationState? {
            let front = try isChanged ? ProcessSerial.frontPID : nil
            return front == execution.process ? .foreground : nil
        }

        private func helperNotifications(from owner: ProcessInstance) async throws(AutomationError) -> NotificationStream<AXElementHandle>? {
            try await AutomationError.catching {
                let asked = session.accessibility.currentInstant()
                let isSupported = try await session.accessibility.application(owner).access(startingAt: asked) { raw throws(AccessibilityError) in
                    try raw.value(.supportsEventProcessedNotification)?.flag.required() == true
                }
                do throws(AccessibilityError) {
                    return try await isSupported ? session.accessibility.worker(for: owner).notifications(for: [.eventProcessed], startingAt: asked) : nil
                } catch .accessibility(.init(.notificationUnsupported)) { return nil }
            }
        }

        private func received(
            _ proving: (userData: ClosedRange<Int64>, stateID: Int64)?, by owner: ProcessInstance, reports: EventNotifications?, record: @escaping @Sendable (Int) -> Void
        ) async throws(AutomationError) -> Bool {
            switch (proving, reports) {
            case (let expected?, let reports?):
                let received = try await Task.withDeadline(in: session.policy.requests.messagingTimeout, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                    try await AutomationError.catching {
                        try await reports.contains { event in
                            let isExpected = event.stateID == expected.stateID && expected.userData.contains(event.userData)
                            record(isExpected ? Int(event.userData - expected.userData.lowerBound) + 1 : 0)
                            return isExpected && event.userData == expected.userData.upperBound
                        }
                    }
                }
                try AutomationError.require(received == true || !Task.isCancelled, .cancelled)
                let isReceived = try AutomationError.require(received, or: .unansweredMayHaveRun)
                try AutomationError.require(isReceived || !owner.hasExited, .system(.noSuchProcess))
                return isReceived
            case (nil, _), (_, nil): return false
            }
        }
    }

    struct FocusTarget: Sendable {
        let element: Element
        var selection: Selection?

        func settle<Timing: Clock<Duration>>(in delivery: Delivery<Timing>) async throws(AutomationError) { try await delivery.requireKeyboardFocus(element) }

        func requireSelection() async throws(AutomationError) {
            let isSelected = try await AutomationError.catching { try await element.selectionMatches(selection) }
            try AutomationError.require(isSelected, .readBack(nil))
        }
    }
}
