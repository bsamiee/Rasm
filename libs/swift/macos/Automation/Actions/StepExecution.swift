internal import AppKit
@unsafe @preconcurrency internal import ApplicationServices.HIServices
internal import Applications
internal import AsyncAlgorithms
internal import CasePathsCore
internal import Concurrency
internal import CoreGraphics
internal import Encoding
internal import Keyboard
internal import OrderedCollections
internal import Processes
internal import Rendering
internal import Synchronization
internal import System
internal import WindowServer

// --- [MODELS] --------------------------------------------------------------------------

extension ActionStep {
    // --- [STEPS]

    private struct ReadyStep {
        var planned: Planned
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var landing: (number: CGWindowID, owner: pid_t, element: AXUIElement?, host: CGWindowID?, frame: CGRect)?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var unrestored: AutomationError?
        var aimed: Int?

        consuming func with(_ edit: (inout Self) -> Void) -> Self {
            edit(&self)
            return self
        }
    }

    private struct TextState: Equatable, Sendable {
        let value: AttributeValue.Scalar?
        let characters: Int?
        let selection: Control.TextRange?
        let marked: String?
    }

    // --- [SURFACES]

    struct PressSurface: Equatable, Sendable {
        static let chrome: [NSAccessibility.Attribute] = [.closeButton, .minimizeButton, .zoomButton, .fullScreenButton, .titleUIElement]
        static let passive: Set<NSAccessibility.Action> = [.raise, .showMenu, .scrollToVisibleAction]
        static let taking: [NSAccessibility.Attribute] = [.focused, .value]
        static let titleBar = Task { @MainActor in NSWindow.frameRect(forContentRect: .zero, styleMask: .titled).height }

        let point: CGPoint
        let window: CGRect
        let titled: CGFloat
        let parts: [CGRect]
        let bars: [CGRect]
        let resizable: Bool
        let responsive: Bool

        func startsWindowSession(within margin: CGFloat) -> Bool {
            let band = parts.map { part in 2 * (part.midY - window.minY) }.reduce(titled, max)
            return switch (resizable && !window.insetBy(dx: margin, dy: margin).contains(point), responsive) {
            case (true, _): true
            case (false, true): false
            case (false, false): point.y - window.minY < band || bars.contains { bar in bar.contains(point) }
            }
        }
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

        func outcome(of prepared: ReadyStep, amid changes: AsyncStream<ApplicationSession.Message>) async throws(AutomationError) -> StepOutcome {
            let refused = { (failure: AutomationError, proof: StepOutcome.Proof) in
                StepOutcome(proof: failure.reason == .system(.noSuchProcess) ? .exit : proof, tried: [StepOutcome.Attempt(route: .accessibility, failure: failure)])
            }
            let confirmed: StepOutcome =
                switch prepared.planned.plan {
                case .posting(let entry, let inputs, let readBack): try await deliver(inputs, along: entry, readBack, prepared)
                case .proven(.accepted):
                    switch await Result(catching: { () async throws(AutomationError) in
                        try await settling(
                            after: { true },
                            { limit async throws(AutomationError) in
                                try await session.next(
                                    { [activation = prepared.activation] change in
                                        await session.evidence(of: change, target: target).map { evidence in
                                            StepOutcome(proof: .change, activation: activation ?? change[case: \.prompting].flatMap(\.activation), evidence: evidence)
                                        }
                                    }, in: changes, clock: environment.clock, within: limit)
                            })
                    }) {
                    case .success(let observed): observed ?? StepOutcome(proof: .accepted)
                    case .failure(let failure): refused(failure, .accepted)
                    }
                case .proven(let proof): StepOutcome(proof: proof)
                case .answered(let readBack):
                    switch await Result(catching: { () async throws(AutomationError) in try await confirm(readBack, through: .accessibility, seeing: changes) }) {
                    case .success(let observed): observed
                    case .failure(let failure): refused(failure, .unanswered)
                    }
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
                openedContainer: prepared.openedContainer, restored: AutomationError.joined([prepared.planned.restored, confirmed.restored, prepared.unrestored]))
        }

        private func deliver(_ inputs: [Input], along entry: InputRoute, _ readBack: ReadBack, _ prepared: ReadyStep) async throws(AutomationError) -> StepOutcome {
            let lifted = try environment.held.withLock { contacts throws(AutomationError) -> HeldContact? in
                let overlap = inputs.first { input in input.edges.contains(.down) && contacts[input.contact] != nil }
                return switch overlap {
                case .some: throw .init(.refused)
                case nil: inputs.count == 1 && inputs[0].edges == [.up] ? contacts[inputs[0].contact] : nil
                }
            }
            let allowed = InputRoute.Kind.allowed(from: step.from, through: environment.policy.through)
            let barred = foreign && InstanceState.Window.listed(in: session.connection, where: \.statusBar).contains { bar in bar.number == prepared.planned.window }
            let target = prepared.planned.window
            let process = session.instance.process.pid
            let front = try ProcessSerial.frontPID
            let focusing =
                !foreign && allowed.contains(.focused)
                && (step.from == .focused || (step.from ?? .accessibility) == .accessibility && front != process && inputs.contains { input in input.contact.is(\.key) || input.contact.is(\.text) })
                && (target.flatMap { number in windowRecords.first { row in row.id == number } ?? session.connection.window(id: number, reading: []) }?.isTransientSurface != true)
            let route: InputRoute =
                switch (lifted, entry) {
                case (let lifted?, _): lifted.route
                case (nil, .window(let number)) where focusing && number != 0: .focused(number: number)
                case (nil, _): entry
                }
            return switch allowed.contains(route.kind) && !(foreign && route.kind == .focused) {
            case true: try await attempt(route, inputs, readBack, prepared, lifted: lifted, barred: barred)
            case false: throw .init(.undelivered(routes: [StepOutcome.Attempt(route: route.kind, failure: .init(.refused))]))
            }
        }

        private func attempt(
            _ route: InputRoute, _ inputs: [Input], _ readBack: ReadBack, _ prepared: ReadyStep, lifted: HeldContact?, barred: Bool
        ) async throws(AutomationError) -> StepOutcome {
            let process = session.instance.process.pid
            let pressing = inputs.contains { input in input.contact.is(\.button) }
            let pointed = pressing ? inputs.first?.path.first : nil
            let under = try pointed.flatMap { pointed throws(AutomationError) in
                try ActionStep.window(
                    holding: pointed, of: process, among: prepared.landing.map { landing in [landing.number] } ?? [], windowRecords: windowRecords, connection: session.connection,
                    policy: environment.policy)
            }
            let pressed: PressSurface? =
                switch (inputs.contains(where: { input in input.contact.is(\.button) && input.edges.contains(.down) }) ? under : nil, pointed) {
                case (let under?, let pointed?): try await surface(of: Set([under.number, under.host].compactMap(\.self)), under: under.element, at: CGPoint(x: pointed.at.x, y: pointed.at.y))
                case (nil, _), (_, nil): nil
                }
            switch pressed {
            case let surface? where surface.startsWindowSession(within: environment.policy.resizeMargin): throw AutomationError(.startsWindowDrag)
            case .some, nil: ()
            }
            let corners = { (frame: CGRect) -> [Double] in [frame.minX, frame.minY, frame.maxX, frame.maxY] }
            let resolved = inputs.map { input in
                lifted.map { lifted in
                    Input(
                        contact: input.contact.key.flatMap { _ in lifted.release.keyCode }.map { code in Input.Contact.key(.code(code)) } ?? input.contact, path: input.path, hold: input.hold,
                        modifiers: lifted.release.modifiers, schedule: input.schedule, edges: input.edges)
                } ?? input
            }
            switch (pointed, prepared.landing, under) {
            case (_?, _?, nil): throw AutomationError(.notOpen(nearest: nil))
            case (_?, let landing?, let under?)
            where under.number != landing.number || !corners(landing.frame).elementsEqual(corners(under.frame), by: { start, end in abs(start - end) <= environment.policy.landingTolerance }):
                throw AutomationError(.notOpen(nearest: nil))
            case (nil, _, _), (_, nil, _), (_?, _?, _?): ()
            }
            let hosted = { () throws(AutomationError) -> Set<CGWindowID> in
                let rows = InstanceState.Window.listed(in: session.connection, where: \.onScreen)
                let served = try InstanceState.Window.servers(among: rows, for: process)
                return Set(rows.lazy.filter { row in served.contains(row.owner) }.map(\.number))
            }
            let observing = environment.policy.observations
            let drawing: Capture.Source? =
                (readBack.is(\.change) || readBack.is(\.pixels)) && !barred && observing.contains(.pixels)
                ? pictured.map(Capture.Source.element(ref:)) ?? target.window.map { number in .windows(numbers: [number]) } : nil
            let summoning = try readBack.is(\.change) && barred ? environment.policy.foreground.map { consent throws(AutomationError) in (listed: try hosted(), consent: consent) } : nil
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
                let typing = inputs.contains { input in input.contact.is(\.key) || input.contact.is(\.text) }
                let readText: (@Sendable () async -> TextState?)? =
                    readBack.is(\.change) && typing
                    ? { @Sendable [session, process, control = target.control] () async -> TextState? in
                        await Result { () async throws(AutomationError) in
                            try await session.perform(on: control) { resolved throws(AutomationError) -> TextState? in
                                let aimed: AXUIElement? =
                                    switch resolved {
                                    case let resolved?: resolved
                                    case nil: try AXUIElementCreateApplication(process).elements(.focusedUIElement).first
                                    }
                                return try aimed.map { element throws(AutomationError) in
                                    let value = try element.value(.value)?.scalar
                                    let characters = try element.value(.numberOfCharacters)?.integer
                                    let selection = try element.value(.selectedTextRange)?.range.map { range in Control.TextRange(location: range.location, length: range.length) }
                                    let marked: String? =
                                        try (value == nil && characters == nil)
                                        ? (element.parameterized(.textMarkerRangeForUIElement, element) as CFTypeRef?).flatMap { (whole: CFTypeRef) throws(AutomationError) -> CFTypeRef? in
                                            try element.parameterized(.stringForTextMarkerRange, whole)
                                        } as? String : nil
                                    return TextState(value: value, characters: characters, selection: selection, marked: marked)
                                }
                            }
                        }[case: \.success].flatMap(\.self)
                    } : nil
                let beforeText: TextState? = await readText?()
                let textCheck: (before: TextState, read: @Sendable () async -> TextState?)? = readText.flatMap { read in beforeText.map { before in (before, read) } }
                let seen = await session.messages()
                let receipts = await session.eventReports()
                let valued: AsyncStream<Void>? =
                    switch readBack {
                    case .position: session.notices(of: .valueChanged)
                    case .posting, .change, .pixels, .value: nil
                    }
                let focus: (ref: Int, events: AsyncStream<ApplicationSession.Message>, notices: AsyncStream<Void>)? =
                    switch lifted == nil ? prepared.planned.focusRef : nil {
                    case let ref?: (ref, await session.messages(), session.notices(of: .focusedUIElementChanged))
                    case nil: nil
                    }
                let received = Atomic<Bool>(false)
                let posted = try await route.post(
                    consume delivery, for: process, connection: session.connection, clock: environment.clock,
                    beforeKeyboard: { () async throws(AutomationError) in
                        switch focus {
                        case let focus?:
                            try await requireKeyboardFocus(
                                focus.ref, seeing: focus.events, notices: focus.notices, retryFocus: route.kind == .focused && !inputs.contains { input in input.contact.is(\.button) })
                        case nil: ()
                        }
                    },
                    matching: { proving async throws(AutomationError) in
                        try await confirm(readBack, through: route.kind, seeing: seen, valued: valued, receipts: receipts, shot: shot, textCheck: textCheck, proving: proving) { delivered in
                            received.store(delivered, ordering: .relaxed)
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
                let restored = AutomationError.joined(failures)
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
                            switch shown.isStrictSubset(of: listed) ? fronts : nil {
                            case let fronts?: try await session.next({ change in change[case: \.frontmost] == false ? true : nil }, in: fronts, clock: environment.clock)
                            case nil: nil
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

        private func surface(of numbers: Set<CGWindowID>, under hit: AXUIElement?, at point: CGPoint) async throws(AutomationError) -> PressSurface? {
            let own = try hit.flatMap { hit throws(AutomationError) in try hit.role == .window ? hit : hit.elements(.window).first }
            let window = try AXUIElementCreateApplication(session.instance.process.pid).elements(.windows).first { window in window.drawingWindowID.map(numbers.contains) == true } ?? own
            let framed = try window?.value(.subrole)?.text.map { subrole in NSAccessibility.Subrole(rawValue: subrole) != .unknown } ?? false
            let titled = framed ? await PressSurface.titleBar.value : 0
            return try window.flatMap { window in window.frame.map { frame in (element: window, frame: frame) } }.map { window throws(AutomationError) -> PressSurface in
                let parts = window.element.attributeBatch(PressSurface.chrome).handles.dropFirst().compactMap(\.frame)
                let responsive: Bool =
                    switch hit.flatMap({ hit in hit == window.element ? nil : (hit, hit.actions().actions.contains { action in !PressSurface.passive.contains(action) }) }) {
                    case nil: false
                    case (_, true)?: true
                    case (let hit, false)?: try PressSurface.taking.map { attribute throws(AutomationError) in try hit.settable(attribute) }.contains(true)
                    }
                return try PressSurface(
                    point: point, window: window.frame, titled: titled, parts: parts,
                    bars: window.element.elements(.children).filter { child in child.role == .toolbar }.compactMap(\.frame), resizable: window.element.settable(.size), responsive: responsive)
            }
        }

        private func requireKeyboardFocus(_ ref: Int, seeing events: AsyncStream<ApplicationSession.Message>, notices: AsyncStream<Void>, retryFocus: Bool) async throws(AutomationError) {
            let focused = { @Sendable (writing: Bool) async throws(AutomationError) -> Bool in
                try await session.perform(on: ref) { element throws(AutomationError) in
                    switch (writing, element) {
                    case (true, let element?): _ = element.writeAttribute(.focused, value: true as NSNumber)
                    case (false, _), (_, nil): ()
                    }
                    return try element?.acceptsKeyboardFocus() == true
                }
            }
            let ready: Bool =
                switch try await focused(false) {
                case true: true
                case false where retryFocus: try await focused(true)
                case false: false
                }
            let awaited: Bool =
                switch ready {
                case true: true
                case false:
                    try await Task.withTimeout(session.policy.messagingTimeout, clock: environment.clock) { () async throws(AutomationError) -> Bool in
                        let wakes = merge(
                            events.compactMap { message -> Result<Void, AutomationError>? in
                                switch message {
                                case .event(let event) where event.change.is(\.focused): .success(())
                                case .failure(let failure), .state(.failed(let failure)): .failure(failure)
                                case .state(.exited): .failure(AutomationError(.system(.noSuchProcess)))
                                case .event, .state(.running), .observation: nil
                                }
                            }, notices.map { _ in Result<Void, AutomationError>.success(()) })
                        return try await wakes.compactMap { wake async -> Result<Bool, AutomationError>? in
                            switch wake {
                            case .failure(let failure): .failure(failure)
                            case .success:
                                switch await Result(catching: { () async throws(AutomationError) in try await focused(false) }) {
                                case .success(true): .success(true)
                                case .success(false): nil
                                case .failure(let failure): .failure(failure)
                                }
                            }
                        }.first { _ in true }?.get() ?? false
                    } ?? false
                }
            switch try await awaited ? true : focused(false) {
            case true: ()
            case false: throw .init(.readBack(nil))
            }
        }

        private func confirm(
            _ readBack: ReadBack, through kind: InputRoute.Kind, seeing events: AsyncStream<ApplicationSession.Message>, valued: AsyncStream<Void>? = nil,
            receipts: AsyncStream<ApplicationSession.EventReceipt>? = nil, shot: (source: Capture.Source, first: CGImage, second: CGImage)? = nil,
            textCheck: (before: TextState, read: @Sendable () async -> TextState?)? = nil, proving: (userData: ClosedRange<Int64>, stateID: Int64)? = nil, received: @Sendable (Bool) -> Void = { _ in }
        ) async throws(AutomationError) -> StepOutcome {
            let clock = environment.clock
            let receipt = Task { await Result { () async throws(AutomationError) -> Bool in try await session.delivered(proving, in: receipts, clock: clock) } }
            defer { receipt.cancel() }
            let delivered = { @Sendable in
                await withTaskCancellationHandler {
                    await receipt.value[case: \.success] == true
                } onCancel: {
                    receipt.cancel()
                }
            }
            func arrived() async -> Result<Bool, AutomationError> {
                let arrival = await receipt.value
                received(arrival[case: \.success] == true)
                return arrival
            }
            switch readBack {
            case .posting:
                let local: StepOutcome.Proof = kind == .accessibility ? .accepted : .posted
                return switch await arrived() {
                case .success(true): StepOutcome(proof: .delivered)
                case .success(false): StepOutcome(proof: local)
                case .failure(let failure) where failure.reason == .unansweredMayHaveRun: StepOutcome(proof: local, tried: [StepOutcome.Attempt(route: kind, failure: failure)])
                case .failure(let failure): throw failure
                }
            case .change, .pixels:
                let found: StepOutcome.Evidence? =
                    switch readBack {
                    case .change:
                        try await settling(after: delivered) { limit async throws(AutomationError) in
                            try await session.next(
                                { (change: InstanceEvent.Change) async -> StepOutcome.Evidence? in await session.evidence(of: change, target: target) }, in: events, clock: clock, within: limit)
                        }
                    case .posting, .pixels, .value, .position: nil
                    }
                let arrival = await arrived()
                let missing = StepOutcome(proof: .unanswered, tried: [StepOutcome.Attempt(route: kind, failure: arrival[case: \.failure] ?? .init(.noChangeSeen))])
                let textChanged: Bool =
                    switch (found, textCheck) {
                    case (nil, let check?): (await check.read()).map { after in after != check.before } == true
                    case (.some, _), (nil, nil): false
                    }
                return switch (found, textChanged, shot) {
                case (let evidence?, _, _): StepOutcome(proof: .change, evidence: evidence)
                case (nil, true, _): StepOutcome(proof: .change, evidence: StepOutcome.Evidence(ref: target.control, change: .value))
                case (nil, false, let shot?):
                    switch await Result(catching: { () async throws(AutomationError) in
                        try await AutomationError.catching(as: { (_: any Error) in .cancelled }) { try await clock.sleep(for: readBack.is(\.pixels) ? environment.policy.inputTiming.settle : .zero) }
                        return try await drawn(shot)
                    }) {
                    case .success(let evidence?): StepOutcome(proof: .change, evidence: evidence)
                    case .success(nil): missing
                    case .failure(let failure): StepOutcome(proof: .unanswered, tried: [StepOutcome.Attempt(route: kind, failure: failure)])
                    }
                case (nil, false, nil): missing
                }
            case .value(let attribute, let before, let after, let masked):
                let read = { @Sendable () async throws(AutomationError) -> AttributeValue.Scalar? in
                    try await session.perform(on: target.control) { element throws(AutomationError) in try element?.value(attribute)?.scalar }
                }
                let first = try await read()
                let awaited: Result<AttributeValue.Scalar?, AutomationError>? =
                    try await first.states(after, masked: masked, emptyAllowsNewline: true)
                    ? .success(first)
                    : settling(after: delivered) { limit async throws(AutomationError) in
                        try await session.next(
                            { (change: InstanceEvent.Change) async -> Result<AttributeValue.Scalar?, AutomationError>? in
                                switch await session.evidence(of: change, target: target) {
                                case .some:
                                    switch await Result(catching: read) {
                                    case .success(let value) where value.states(after, masked: masked, emptyAllowsNewline: true): .success(value)
                                    case .success: nil
                                    case .failure(let failure): .failure(failure)
                                    }
                                case nil: nil
                                }
                            }, in: events, clock: clock, within: limit)
                    }
                let value: AttributeValue.Scalar? =
                    switch awaited {
                    case let awaited?: try awaited.get()
                    case nil: try await read()
                    }
                let matches = value.states(after, masked: masked, emptyAllowsNewline: true)
                _ = (matches ? receipt : nil).map { waiting in waiting.cancel() }
                _ = await arrived()
                return switch value {
                case _ where matches: StepOutcome(proof: .value)
                case before: StepOutcome(proof: .unanswered)
                case let value: throw .init(.readBack(value))
                }
            case .position(let before):
                let position = { @Sendable () async throws(AutomationError) -> [Double] in
                    try await step.scrolled(.reading, on: session, windowRecords: windowRecords, policy: environment.policy)?.position ?? before
                }
                let reached: [Double]? = try await settling(after: delivered) { limit async throws(AutomationError) in
                    try await Task.withTimeout(limit, clock: clock) { () async throws(AutomationError) -> [Double] in
                        let values = valued ?? session.notices(of: .valueChanged)
                        let first = try await position()
                        return try await first == before ? values.map { _ in await Result(catching: position) }.first { moved in moved[case: \.success] != before }?.get() ?? before : first
                    }
                }
                _ = await arrived()
                let after = switch reached {
                case let reached?: reached
                case nil: try await position()
                }
                return StepOutcome(proof: after != before && after.count == before.count ? .value : .unanswered)
            }
        }

        private func settling<Value: Sendable>(
            after arrived: @escaping @Sendable () async -> Bool, _ wait: @escaping @Sendable (Duration) async throws(AutomationError) -> Value?
        ) async throws(AutomationError) -> Value? {
            let (clock, settle, limit) = (environment.clock, environment.policy.inputTiming.settle, session.policy.messagingTimeout)
            let start = clock.now
            let changes = await session.messages()
            return try await Task.race(
                { () async throws(AutomationError) -> Value? in try await wait(limit + settle) },
                until: { () async -> Result<Value?, AutomationError>? in
                    switch await arrived() {
                    case true:
                        _ = await changes.debounce(for: settle, clock: clock).first { _ in true }
                        return .success(nil)
                    case false:
                        return await Result(catching: { () async throws(AutomationError) in
                            try await AutomationError.catching(as: { (_: any Error) in .cancelled }, { try await clock.sleep(until: start.advanced(by: limit), tolerance: .zero) })
                        }).map { _ -> Value? in nil }
                    }
                })
        }

        private func drawn(_ shot: (source: Capture.Source, first: CGImage, second: CGImage)) async throws(AutomationError) -> StepOutcome.Evidence? {
            let image = try await session.still(shot.source)
            return try AutomationError.catching(as: AutomationError.Reason.init) { () throws(RenderingError) in try image.drew(after: shot.first, shot.second) }
                ? StepOutcome.Evidence(ref: shot.source[case: \.element], change: .drawn) : nil
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    func run(on session: ApplicationSession, clipboard: Int?, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> StepOutcome {
        let allowed = InputRoute.Kind.allowed(from: from, through: environment.policy.through)
        switch (from, allowed.isEmpty) {
        case (.source, _), (_, true): throw .init(.undelivered(routes: [.init(route: from ?? .accessibility, failure: .init(.refused))]))
        case (_, false): ()
        }
        let waypoints: [PointerTarget] =
            switch action {
            case .input(_, let path, _, _, _, _, _, _): path
            case .arrange, .press, .set, .select, .replace: []
            }
        let path = waypoints.compactMap(\.binding)
        let refs = [action.ref].compactMap(\.self) + path
        let scoped = Array(OrderedSet([reference].compactMap(\.self) + waypoints.compactMap { target in target[case: \.scoped] }))
        let bounds = Set(scoped.map(\.binding))
        switch (Task.isCancelled, refs.allSatisfy { ref in ref >= 0 || bounds.contains(ref) }) {
        case (true, _): throw .init(.cancelled)
        case (false, false): throw .init(.notOpen(nearest: nil))
        case (false, true): try await session.validate(scoped)
        }
        return switch (action, reference) {
        case (.press(_, let name), let scope?) where (from ?? .accessibility) == .accessibility: try await session.invoke(name, on: scope)
        case (.arrange(let ref, let arrangement, let motion), _): try await session.applyArrangement(arrangement, at: ref, motion: motion, policy: environment.policy, clock: environment.clock)
        case (.set(let ref, let value), _) where ref == clipboard:
            switch try value.text.map({ text throws(AutomationError) in try Pasteboard.write(text, to: .general) }) {
            case .some: StepOutcome(proof: .accepted)
            case .none: throw .init(.invalidValue(value))
            }
        case (.press(let ref, _), _), (.set(let ref, _), _), (.select(let ref, _), _), (.replace(let ref, _, _), _), (.input(_, _, .some(let ref), _, _, _, _, _), _):
            try await reaching([ref], on: session, environment: environment)
        case (.input(_, _, .none, _, _, _, _, _), _): try await reaching(path, on: session, environment: environment)
        }
    }

    private func reaching(_ refs: [Int], on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> StepOutcome {
        let closed = try await Array(
            refs.async.map { ref async -> Result<Int?, AutomationError> in
                switch await (Result { () async throws(AutomationError) in _ = try await session.resolve(ref, opening: false) }) {
                case .success: .success(nil)
                case .failure(let failure) where failure.reason.is(\.notOpen): .success(ref)
                case .failure(let failure): .failure(failure)
                }
            }
        ).map { closed throws(AutomationError) in try closed.get() }.compactMap(\.self)
        let attempt = { () async throws(AutomationError) in try await execute(on: session, environment: environment) }
        switch closed.isEmpty ? nil : closed {
        case nil: return try await attempt()
        case let closed?:
            let scoped = try await session.presenting(
                closed, foreground: environment.policy.foreground, retained: { outcome in outcome.openedContainer != nil }, clock: environment.clock,
                { _ async throws(AutomationError) in try await attempt() })
            return scoped.value.with { outcome in
                outcome.activation = scoped.activation ?? outcome.activation
                outcome.restored = AutomationError.joined([outcome.restored, scoped.restored])
            }
        }
    }

    private func execute(on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> StepOutcome {
        let process = session.instance.process.pid
        let windowRecords = session.connection.windows()
        let changes = await session.messages()
        let placed = await session.placements()
        let initialRef: Int? =
            switch action {
            case .input(_, let path, .none, _, _, _, _, _): path.first?.binding
            default: action.ref
            }
        let initialContainer = await session.container(of: initialRef)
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
                    windowRecords: windowRecords, environment: environment)
            case (.arrange, _): throw .init(.refused)
            }
        let foreign = prepared.planned.window.flatMap { number in InstanceState.Window.described(number, in: session.connection)?.owner }.map { owner in owner != process } ?? false
        let targetContainer = await session.container(of: prepared.aimed) ?? initialContainer
        let target = ApplicationSession.ActionTarget(window: (foreign ? prepared.landing?.host : nil) ?? prepared.planned.window, control: prepared.aimed, container: targetContainer, placed: placed)
        return try await Delivery(
            step: self, session: session, target: target, pictured: session.pictured(prepared.aimed, in: target.window), foreign: foreign, windowRecords: windowRecords, environment: environment
        ).outcome(of: prepared, amid: changes)
    }

    private func targeting(_ ref: Int, on session: ApplicationSession, environment: InputEnvironment<some Clock<Duration>>) async throws(AutomationError) -> ReadyStep {
        try await session.requireReachable(control: ref, window: nil)
        let opening: (action: NSAccessibility.Action?, validating: Bool)
        let firstPlan = await Result { () async throws(AutomationError) in try await session.plan(self, on: ref, presented: false, policy: environment.policy) }
        let unopened = firstPlan[case: \.failure]?.reason == .disabled ? await session.isUnopenedMenuItem(ref) : false
        switch firstPlan {
        case .success(let read):
            switch read.plan[case: \.opening] {
            case let action?: opening = (action, false)
            case nil: return ReadyStep(planned: read, aimed: ref)
            }
        case .failure(let failure) where failure.reason.is(\.notOpen): opening = (nil, false)
        case .failure where unopened: opening = (nil, true)
        case .failure(let failure): throw failure
        }
        let keeping =
            switch action {
            case .press: opening.action != nil
            case .arrange, .set, .select, .replace, .input: false
            }
        let presented = try await session.presenting([ref], foreground: environment.policy.foreground, by: opening.action, keeping: keeping, validating: opening.validating, clock: environment.clock) {
            containers async throws(AutomationError) in (plan: try await session.plan(self, on: ref, presented: opening.action != nil, policy: environment.policy), shown: containers.last?.ref)
        }
        let shown: Int? = keeping ? presented.value.shown : nil
        let planned = shown != nil && presented.activation == nil ? Planned(window: presented.value.plan.window, plan: .proven(.unchanged)) : presented.value.plan
        return ReadyStep(planned: planned, activation: presented.activation, openedContainer: shown, unrestored: presented.restored, aimed: ref)
    }

    private func pointing(
        _ contact: Input.Contact, along path: [PointerTarget], hold: Duration, modifiers: Set<Modifier>, schedule: Input.Schedule, edges: Set<ActionStep.Edge>, windows: [CGWindowID],
        after scrolled: (window: CGWindowID?, position: [Double]), on session: ApplicationSession, windowRecords: [WindowRecord], environment: InputEnvironment<some Clock<Duration>>
    ) async throws(AutomationError) -> ReadyStep {
        let policy = environment.policy
        let process = session.instance.process.pid
        let requested = windows.filter(shown)
        switch (windows.isEmpty, requested.isEmpty) {
        case (false, true): throw .init(.notOpen(nearest: nil))
        case (true, _), (_, false): ()
        }
        let shown = { (number: CGWindowID) -> Bool in InstanceState.Window.described(number, in: session.connection)?.onScreen == true }
        let front = try ProcessSerial.frontPID
        switch (contact, (from ?? .accessibility) == .accessibility, modifiers.contains(.command), path.isEmpty && edges == Self.everyEdge && schedule.count == 1 && hold == .zero && front != process)
        {
        case (.key(let key), true, true, true):
            let prompted = await session.hasPromptingContainer
            switch prompted ? nil : try await session.menuItem(matching: KeyChord(key, modifiers)) {
            case let menuRef?:
                let ready = try await ActionStep(action: .press(ref: menuRef, action: .press), from: from).targeting(menuRef, on: session, environment: environment)
                return ready.with { step in
                    step.planned.window = requested.first ?? ready.planned.window ?? windowRecords.first { row in row.isDocumentWindow(of: process) && shown(row.id) }?.id
                }
            case nil: ()
            }
        default: ()
        }
        let reached = try await Array(
            path.async.map { target in
                await Result { () async throws(AutomationError) in
                    switch target {
                    case .point(let sample): (sample: sample, window: CGWindowID?.none, tried: [StepOutcome.Attempt](), scrolled: StepOutcome.Scrolled?.none)
                    case .element, .scoped:
                        switch target.binding {
                        case let ref?: try await session.perform(on: ref) { element throws(AutomationError) in try Self.reach(element, by: contact) }
                        case nil: throw .init(.absent)
                        }
                    }
                }
            }
        ).map { reached throws(AutomationError) in try reached.get() }
        let samples = reached.map(\.sample)
        let numbers = windows.isEmpty ? reached.compactMap(\.window).filter(shown) : requested
        let landing = try samples.first.flatMap { start throws(AutomationError) in
            try Self.window(holding: start, of: process, among: numbers, windowRecords: windowRecords, connection: session.connection, policy: policy)
        }
        let pointedRef: Int? = samples.count == 1 ? path.first?.binding : nil
        let aimed: Int? =
            switch action.ref ?? pointedRef {
            case let ref?: ref
            case nil:
                try await landing?.element?.parentChain.async.map { link in
                    await Result { () async throws(AutomationError) in try await session.reference(of: link.mapError(AutomationError.init).get()) }
                }.first { found in found != .success(nil) }?.get()
            }
        let keyed =
            switch contact {
            case .key, .text, .modifiers: true
            case .button, .hover, .wheel: false
            }
        let application = AXUIElementCreateApplication(process)
        let held = try keyed ? application.elements(.focusedUIElement).first : nil
        let focusedWindow = try keyed ? application.elements(.focusedWindow).lazy.compactMap(\.drawingWindowID).first(where: shown) : nil
        let holder = try held.flatMap { element throws(AutomationError) in try element.elements(.window).first?.drawingWindowID ?? element.drawingWindowID }
        let resting =
            try keyed && held == nil
            ? application.elements(.mainWindow).lazy.compactMap(\.drawingWindowID).first(where: shown) ?? windowRecords.first { row in row.isDocumentWindow(of: process) && shown(row.id) }?.id : nil
        let focus: (window: CGWindowID, drawing: CGWindowID)? =
            switch (keyed, requested.first ?? focusedWindow ?? resting, holder, held?.drawingWindow(using: windowRecords)) {
            case (false, _, _, _): nil
            case (true, let target?, let holder?, let drawing?) where holder == target: (target, drawing)
            case (true, let target?, nil, nil): (target, target)
            case (true, _, _, _): throw AutomationError(.absent)
            }
        let window = focus?.window ?? scrolled.window ?? landing?.number ?? numbers.first
        let route = (focus?.drawing ?? window).map(InputRoute.window(number:))
        switch contact {
        case .button, .wheel:
            try await session.requireReachable(
                control: aimed, window: window, point: path.first?[case: \.point].map { sample in CGPoint(x: sample.at.x, y: sample.at.y) })
        case .hover, .key, .text, .modifiers: ()
        }
        let hosted = landing.map { landing in landing.owner != process && front != process } == true
        let semantic =
            (pointedRef != nil || hosted) && InputRoute.Kind.allowed(from: from, through: policy.through).contains(.accessibility)
            && contact == .button(.left) && samples.count == 1 && samples.first?.pressure == nil && samples.first?.tilt == nil && edges == Self.everyEdge && schedule.count == 1
            && modifiers.isEmpty && hold == .zero
        let startElement: AXUIElement? =
            switch (semantic, landing?.element, pointedRef) {
            case (true, let hit?, _): hit
            case (true, nil, let ref?): await Result { () async throws(AutomationError) in try await session.resolve(ref, opening: false) }[case: \.success]
            case (false, _, _), (true, nil, nil): nil
            }
        let meant = try startElement.flatMap { start throws(AutomationError) in
            try Self.nearest(along: start.parentChain) { ancestor throws(AutomationError) -> (element: AXUIElement, effect: StepOutcome.Resolved.Effect)?? in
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
            case (let pressed?, _) where !pressed.plan.is(\.opening):
                pressed.with { planned in
                    planned.window = pressed.window ?? window
                    planned.tried = tried + pressed.tried
                    planned.frame = nil
                    planned.restored = nil
                }
            case (_, let route?):
                Planned(
                    window: window,
                    plan: .posting(
                        route: route, inputs: [Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)],
                        readBack: scrolled.position.isEmpty ? ReadBack(contact: contact, edges: edges, observing: policy.observations) : .position(before: scrolled.position)), tried: tried)
            case (_, nil): throw AutomationError(.absent)
            }
        return ReadyStep(planned: planned, landing: landing, resolution: resolution, revealed: reached.compactMap(\.scrolled).last, aimed: aimed)
    }
}
