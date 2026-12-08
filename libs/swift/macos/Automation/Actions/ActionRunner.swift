import AppKit
@unsafe @preconcurrency import ApplicationServices
import CasePathsCore
import Concurrency
package import CoreGraphics
import Diagnostics
package import Encoding
import Files
import Foundation
import Host
import Processes
import SPI.SkyLight
import System

import struct os.OSAllocatedUnfairLock

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [RUNNING]

    fileprivate struct StepRun: Sendable {
        let outcome: StepOutcome
        let generator: SystemRandomNumberGenerator
    }

    fileprivate func run(
        on session: ApplicationSession,
        clipboard: Int,
        environment: InputEnvironment,
        held: OSAllocatedUnfairLock<[Input.Contact: HeldContact]>,
        generator initialGenerator: SystemRandomNumberGenerator,
        clock: some Clock<Duration> & Sendable,
        reaching: Bool = true,
    ) async throws(ApplicationFailure) -> StepRun {
        var generator: SystemRandomNumberGenerator = initialGenerator
        if reaching {
            let references: [Int] =
                switch action {
                    case .arrange, .set(clipboard, _): []
                    case .input(_, let path, .none, _, _, _, _, _): path.compactMap { target in target[case: \.element] }
                    default: action.ref.map { ref in [ref] } ?? []
                }
            var closed: [Int] = []
            for ref in references {
                do throws(ApplicationFailure) {
                    try await session.perform(on: ref) { _ throws(ApplicationFailure) -> Void in }
                } catch  where error.reason.is(\.notOpen) {
                    closed.append(ref)
                }
            }
            if !closed.isEmpty {
                let scoped = try await session.presenting(closed[...], clock: clock) { _ async throws(ApplicationFailure) in
                    try await run(on: session, clipboard: clipboard, environment: environment, held: held, generator: generator, clock: clock, reaching: false)
                }
                var outcome = scoped.value.outcome
                outcome.activation = scoped.activation ?? outcome.activation
                outcome.restored = outcome.restored ?? scoped.restored
                return StepRun(outcome: outcome, generator: scoped.value.generator)
            }
        }
        let process: pid_t = session.instance.process.pid
        let changes: AsyncStream<ApplicationSession.Message> = await session.messages()
        let placed: [Int: CGWindowID] = await session.placements()
        let hosted = { () throws(ApplicationFailure) -> Set<CGWindowID> in
            let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly)
            let served: [InstanceState.Window] = try rows.filter { (row: InstanceState.Window) throws(ApplicationFailure) -> Bool in
                guard row.owner != process else { return true }
                return try responsibleProcess(of: row.owner) == process
            }
            return Set(served.map(\.number))
        }
        let scrolling = { @Sendable (mode: Scrolling) async throws(ApplicationFailure) -> Scroll? in
            guard case .input(.wheel(let by, let unit), let path, .none, _, _, _, _, _) = action, let target = path.first else { return nil }
            let allowed: Scrolling = unit == .pixel || mode != .writing ? mode : .reading
            return try await session.perform(on: target[case: \.element]) { element throws(ApplicationFailure) in
                try Self.scroll(element, at: target[case: \.point], of: process, by: by, scrolling: allowed)
            }
        }
        let planned: Plan
        var activation: ApplicationSession.ActivationState?
        var openedContainer: Int?
        var landing: HitTarget?
        var resolution: StepOutcome.Resolved?
        var revealed: StepOutcome.Scrolled?
        var unrestored: ApplicationFailure?
        var aimed: Int? = action.ref
        switch action {
            case .arrange(let ref, let change, let motion):
                let frame = try await session.applyArrangement(change, at: ref, motion: motion)
                return StepRun(outcome: StepOutcome(proof: .value, frame: frame), generator: generator)
            case .set(clipboard, let value):
                guard let text = value.text else { throw ApplicationFailure(subject: "clipboard", reason: .invalidValue(value)) }
                try Pasteboard.write(text, to: .general)
                return StepRun(outcome: StepOutcome(proof: .accepted), generator: generator)
            case .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _), .input(_, _, .some(let ref), _, _, _, _, _):
                let pending: Result<Plan, ApplicationFailure> = await Result { () async throws(ApplicationFailure) in
                    try await session.plan(self, on: ref, presented: false)
                }
                let (through, opening): (Int?, NSAccessibility.Action?) =
                    switch pending {
                        case .success(let read): (read.plan[case: \.opening].map { _ in ref }, read.plan[case: \.opening])
                        case .failure(let failure) where failure.reason.is(\.notOpen): (ref, nil)
                        case .failure(let failure): throw failure
                    }
                let keeping: Bool = if case .press = action { opening != nil } else { false }
                let presented = try await session.presenting(through, by: opening, keeping: keeping, clock: clock) {
                    (containers: [Container]) async throws(ApplicationFailure) -> (plan: Plan, shown: Int?) in
                    switch (pending, opening) {
                        case (.success(let read), .none): (read, nil)
                        case (_, _): (try await session.plan(self, on: ref, presented: opening != nil), containers.last?.ref)
                    }
                }
                openedContainer = keeping ? presented.value.shown : nil
                let unchanged: Bool = openedContainer != nil && presented.activation == nil
                planned = unchanged ? (presented.value.plan.window, .proven(.unchanged), []) : presented.value.plan
                activation = presented.activation
                unrestored = presented.restored
            case .input(let contact, let path, .none, let hold, let modifiers, let schedule, let edges, let windows):
                let scrolled: Scroll? = try await scrolling(from == nil || from == .accessibility ? .writing : .reading)
                if let proof = scrolled?.proof {
                    if proof == .value, let window = scrolled?.host ?? scrolled?.window { await session.invalidate(window: window) }
                    return StepRun(outcome: StepOutcome(proof: proof, scrolled: scrolled?.scrolled), generator: generator)
                }
                var samples: [Input.Sample] = []
                var numbers: [CGWindowID] = windows
                var tried: [StepOutcome.Attempt] = scrolled?.tried ?? []
                for target in path {
                    let reached: (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) =
                        switch target {
                            case .point(let sample): (sample, nil, [], nil)
                            case .element(let ref): try await session.perform(on: ref) { element throws(ApplicationFailure) in try Self.reach(element, at: ref, revealing: contact == .hover) }
                        }
                    samples.append(reached.sample)
                    numbers += reached.window.map { number in [number] } ?? []
                    tried += reached.tried
                    revealed = reached.scrolled ?? revealed
                }
                landing = try samples.first.flatMap { start throws(ApplicationFailure) in try Self.window(holding: start, of: process, among: numbers) }
                if aimed == nil, let hit = landing?.element {
                    for link in hit.ancestors where aimed == nil {
                        let current: AXUIElement = try link.get()
                        aimed = await session.reference(of: current)
                    }
                }
                let shown: CGWindowID? = landing?.number
                let keyed: Bool = contact.is(\.key) || contact.is(\.text) || contact == .modifiers
                let (focused, receiver): (CGWindowID?, pid_t?) =
                    keyed
                    ? try await session.perform(on: nil) { _ throws(ApplicationFailure) -> (CGWindowID?, pid_t?) in
                        let application: AXUIElement = AXUIElementCreateApplication(process)
                        do throws(ApplicationFailure) {
                            return try (application.elements(.focusedWindow).first?.window, application.elements(.focusedUIElement).first?.actualProcess)
                        } catch let failure where failure.reason.is(\.unanswered) || failure.reason.is(\.unansweredMayHaveRun) {
                            return (nil, nil)
                        }
                    } : (nil, nil)
                let window: CGWindowID? = scrolled?.window ?? shown ?? numbers.first ?? focused
                let input = Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)
                guard let route = keyed ? InputRoute.process(receiver: receiver) : window.map(InputRoute.window(number:)) else {
                    throw ApplicationFailure(subject: description, reason: .absent)
                }
                let position: [Double] = scrolled?.position ?? []
                let readBack: ReadBack = position.isEmpty ? ReadBack(contact: contact, edges: edges) : .position(before: position)
                let served: Bool = landing.map { landing in landing.owner != process && landing.element != nil } == true
                let fronted: pid_t? = try WindowServerConnection.frontProcess()
                let plain: Bool =
                    (from == .accessibility || served && fronted != process) && contact == .button(.left) && samples.count == 1
                    && edges == Self.everyEdge && schedule.count == 1 && modifiers.isEmpty && hold == .zero
                let pressing = { (start: AXUIElement) throws(ApplicationFailure) -> (element: AXUIElement, pressable: Bool, role: NSAccessibility.Role?)? in
                    for link in start.ancestors {
                        let current: AXUIElement = try link.get()
                        let role: NSAccessibility.Role? = try current.role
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
                let pressed: Plan? = if let meant, let named { try ActionStep(action: .press(ref: named, action: .press), from: from).plan(on: meant, presented: false) } else { nil }
                let answered: Bool = pressed.map { pressed in pressed.plan.is(\.proven) || pressed.plan.is(\.answered) } == true
                resolution = answered ? named.map { ref in StepOutcome.Resolved(ref: ref, effect: effect) } : nil
                planned =
                    if let pressed, !pressed.plan.is(\.opening) {
                        (pressed.window ?? window, pressed.plan, tried + pressed.tried)
                    } else {
                        (window, .posting(route: route, inputs: [input], readBack: readBack), tried)
                    }
        }
        let reading = { (attribute: NSAccessibility.Attribute) async throws(ApplicationFailure) -> AttributeValue.Scalar? in
            try await session.perform(on: action.ref) { element throws(ApplicationFailure) in try element?.value(attribute)?.scalar }
        }
        let owner: pid_t? = try planned.window.flatMap { (number: CGWindowID) throws(ApplicationFailure) -> pid_t? in
            try InstanceState.Window.described(number)?.owner
        }
        let foreign: Bool = owner.map { owner in owner != process } == true
        let target = ApplicationSession.ActionTarget(window: foreign ? landing?.host ?? planned.window : planned.window, control: aimed, placed: placed)
        let pictured: Int? = await session.pictured(aimed, in: target.window)
        let heard = { @Sendable (change: InstanceEvent.Change) async -> StepOutcome.Evidence? in await session.evidence(of: change, target: target) }
        let confirming = {
            (
                readBack: ReadBack,
                events: AsyncStream<ApplicationSession.Message>,
                kind: InputRoute.Kind,
                values: AsyncStream<Void>?,
                stills: (first: CGImage, second: CGImage)?,
                fallback: Bool,
                processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)?,
                proving: (userData: ClosedRange<Int64>, stateID: Int64)?
            ) async throws(ApplicationFailure) -> (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) in
            let started = clock.now
            let delivered: Bool = try await session.delivered(proving, in: processed?.reports, clock: clock)
            let idles: AsyncStream<ApplicationSession.Processed>? = delivered && processed?.idling == true ? processed?.reports : nil
            let undrawn: StepOutcome.Proof =
                switch (kind, delivered) {
                    case (.accessibility, _): .accepted
                    case (_, true): .delivered
                    case (_, false): .posted
                }
            switch readBack {
                case .posting: return (undrawn, nil, nil)
                case .change:
                    let deadline = started.advanced(by: messagingTimeout)
                    if let pictured, let stills, let idles {
                        let fast: StepOutcome.Evidence? = try await Task.race(
                            { () async throws(ApplicationFailure) -> StepOutcome.Evidence? in
                                try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline))
                            },
                            until: { () async -> Result<StepOutcome.Evidence?, ApplicationFailure>? in
                                let idleResult = await Result { () async throws(ApplicationFailure) in
                                    try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                                }
                                guard case .success(true) = idleResult else { return nil }
                                let drawnResult = await Result { () async throws(ApplicationFailure) in
                                    try await session.still(pictured).drew(after: stills.first, stills.second)
                                }
                                return if case .success(true) = drawnResult { .success(StepOutcome.Evidence(ref: pictured, change: .drawn)) } else { nil }
                            },
                        )
                        if let found = fast { return (.change, found, nil) }
                    } else if let found = try await session.next(heard, in: events, clock: clock) {
                        return (.change, found, nil)
                    }
                    let drawn: Result<Bool, ApplicationFailure>? =
                        if let pictured, let stills {
                            await Result { () async throws(ApplicationFailure) in try await session.still(pictured).drew(after: stills.first, stills.second) }
                        } else {
                            nil
                        }
                    switch (drawn, fallback) {
                        case (.success(true), _): return (.change, StepOutcome.Evidence(ref: pictured, change: .drawn), nil)
                        case (_, true): throw ApplicationFailure(subject: "\(kind)", reason: .noChangeSeen)
                        case (.failure(let failure), false): return (undrawn, nil, StepOutcome.Attempt(route: kind, failure: failure))
                        case (.success(false), false), (.none, false): return (undrawn, nil, nil)
                    }
                case .value(let attribute, let before, let after, let masked):
                    let deadline = started.advanced(by: messagingTimeout)
                    let idled: Bool = try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                    var read: AttributeValue.Scalar? = try await reading(attribute)
                    while !idled, read?.states(after, masked: masked) != true, clock.now < deadline,
                        try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline)) != nil
                    {
                        read = try await reading(attribute)
                    }
                    switch (read?.states(after, masked: masked) == true, read == before) {
                        case (true, _): return (.value, nil, nil)
                        case (false, true): return (undrawn, nil, nil)
                        case (false, false): throw ApplicationFailure(subject: "\(attribute.rawValue) after \(description)", reason: .readBack(read))
                    }
                case .position(let before):
                    let reached: [Double]? = try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(ApplicationFailure) -> [Double] in
                        let first: [Double] = try await scrolling(.reading)?.position ?? before
                        let idled: Bool = try await first == before ? session.drained(idles, clock: clock, within: messagingTimeout) : false
                        let settled: [Double] = try await idled ? scrolling(.reading)?.position ?? before : first
                        guard settled == before, let values else { return settled }
                        let noticed: Result<[Double], ApplicationFailure>? = await values.map { (_: Void) async -> Result<[Double], ApplicationFailure> in
                            await Result { () async throws(ApplicationFailure) in try await scrolling(.reading)?.position ?? before }
                        }.first { (read: Result<[Double], ApplicationFailure>) -> Bool in read[case: \.success] != before }
                        return try noticed?.get() ?? before
                    }
                    let after: [Double] = reached ?? before
                    let moved: Bool = after != before && after.count == before.count
                    return (moved ? .value : undrawn, nil, nil)
            }
        }
        guard case .posting(let entry, let inputs, let readBack) = planned.plan else {
            let asked: ApplicationSession.ActivationState?? =
                switch planned.plan {
                    case .proven(.accepted):
                        try await session.next(
                            { change async -> ApplicationSession.ActivationState?? in
                                await session.evidence(of: change, target: target).map { _ in change[case: \.prompting].flatMap(\.activation) }
                            },
                            in: changes,
                            clock: clock,
                        )
                    case .proven, .answered, .opening, .posting: nil
                }
            let confirmed: (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) =
                switch planned.plan {
                    case .proven(let proof): (asked == nil ? proof : .change, nil, nil)
                    case .answered(let readBack): try await confirming(readBack, changes, .accessibility, nil, nil, false, nil, nil)
                    case .opening, .posting: (.change, nil, nil)
                }
            let outcome = StepOutcome(
                proof: confirmed.proof,
                tried: planned.tried + [confirmed.note].compactMap(\.self),
                activation: activation ?? asked.flatMap(\.self),
                scrolled: revealed,
                resolved: resolution,
                evidence: confirmed.evidence,
                openedContainer: openedContainer,
                restored: unrestored,
            )
            return StepRun(outcome: outcome, generator: generator)
        }
        let lifted: HeldContact? = inputs.count == 1 && inputs[0].edges == [.up] ? held.withLock { $0[inputs[0].contact] } : nil
        let below: Set<InputRoute.Kind> = Set(InputRoute.Kind.allCases.prefix { kind in kind != from && from != nil })
        let bars: [InstanceState.Window] = if foreign { try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll)) } else { [] }
        let barred: Bool = planned.window.map { (number: CGWindowID) -> Bool in bars.contains { (bar: InstanceState.Window) -> Bool in bar.number == number } } == true
        let routes: [InputRoute] =
            lifted.map { lifted in [lifted.route] }
            ?? entry.fallbacks(window: planned.window).filter { route in !below.contains(route.kind) && !(foreign && route.kind == .focused) }
        let partial: Bool = inputs.contains { input in input.edges != Self.everyEdge }
        let (drawing, summoning): (Int?, Bool) =
            switch readBack {
                case .change: (barred ? nil : pictured, barred)
                case .posting, .value, .position: (nil, false)
            }
        let values: AsyncStream<Void>? = if case .position = readBack { session.notices(of: .valueChanged) } else { nil }
        let pressing: Bool = inputs.contains { input in input.contact.is(\.button) }
        var tried: [StepOutcome.Attempt] = planned.tried
        var thrown: ApplicationFailure?
        var delivered: StepOutcome?
        var undelivered: [InputRoute.Kind: ApplicationFailure.Reason] = [:]
        for route in partial ? Array(routes.prefix(1)) : routes where thrown == nil && delivered == nil {
            let attempt = await Result {
                () async throws(ApplicationFailure) -> (
                    proof: StepOutcome.Proof, restored: ApplicationFailure?, notes: [StepOutcome.Attempt], evidence: StepOutcome.Evidence?
                ) in
                var timeline: [(offset: Duration, event: CGEvent)] = []
                var partialInputs: [(input: Input, edge: Input.Edge, indices: Range<Int>)] = []
                for input in inputs {
                    let next = try input.timeline(
                        doubleClick: environment.doubleClick,
                        keyRepeat: environment.keyRepeat,
                        frame: environment.frame,
                        layout: environment.layout,
                        clickState: lifted?.clickState ?? 1,
                        using: &generator,
                    )
                    let shift: Duration = timeline.last?.offset ?? .zero
                    let start = timeline.count
                    timeline += next.map { offset, event in (shift + offset, event) }
                    if input.edges.count == 1, let edge = input.edges.first, !next.isEmpty {
                        partialInputs.append((input, edge, start..<timeline.count))
                    }
                }
                let listed: Set<CGWindowID> = try hosted()
                let fronted: pid_t? = try WindowServerConnection.frontProcess()
                let ahead: Bool = summoning && fronted == process
                if summoning { try await ForegroundGrant.shared.permit(process).get() }
                let fronts: AsyncStream<ApplicationSession.Message>? = if ahead { await session.messages() } else { nil }
                let pointed: Input.Sample? = pressing ? inputs.first?.path.first : nil
                let under: HitTarget? = try pointed.flatMap { (pointed: Input.Sample) throws(ApplicationFailure) -> HitTarget? in
                    try landing.flatMap { (landing: HitTarget) throws(ApplicationFailure) -> HitTarget? in try Self.window(holding: pointed, of: process, among: [landing.number]) }
                }
                let corners = { (frame: CGRect?) -> [Double] in frame.map { frame in [frame.minX, frame.minY, frame.maxX, frame.maxY] } ?? [] }
                let landed: [Double] = corners(landing?.frame)
                let found: [Double] = corners(under?.frame)
                let unmoved: Bool = landed.count == found.count && zip(landed, found).allSatisfy { start, end in abs(start - end) <= 4 }
                guard landing == nil || pointed == nil || under?.number == landing?.number && unmoved else {
                    throw ApplicationFailure(subject: "target under pointer", reason: .notOpen(nearest: []))
                }
                let captured: Result<(first: CGImage, second: CGImage), ApplicationFailure>? =
                    if let drawing {
                        await Result { () async throws(ApplicationFailure) in (try await session.still(drawing), try await session.still(drawing)) }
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
                let seen: AsyncStream<ApplicationSession.Message> = await session.messages()
                let processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)? = await session.processed()
                guard let source = CGEventSource(stateID: .privateState) else { throw ApplicationFailure(subject: "private event source", reason: .refused) }
                let didDispatch: ((IndexSet, Set<Int>) -> Void)? =
                    partialInputs.isEmpty
                    ? nil
                    : { posted, pending in
                        let updates: [(Input.Contact, HeldContact?)] = partialInputs.compactMap { input, edge, indices in
                            let types: Set<CGEventType> =
                                switch (input.contact, edge) {
                                    case (.button, .down): [.leftMouseDown, .rightMouseDown, .otherMouseDown]
                                    case (.button, .up): [.leftMouseUp, .rightMouseUp, .otherMouseUp]
                                    case (.key, .down), (.text, .down): [.keyDown]
                                    case (.key, .up), (.text, .up): [.keyUp]
                                    case (.wheel, _), (.hover, _), (.modifiers, _): []
                                }
                            switch edge {
                                case .down:
                                    let expected: CGEvent? = timeline[indices].last { _, event in types.contains(event.type) }?.event
                                    let code: Int64? = expected.flatMap { event in event.type == .keyDown ? event.getIntegerValueField(.keyboardEventKeycode) : nil }
                                    let press: Int? = pending.first { index in
                                        guard indices.contains(index) else { return false }
                                        let event: CGEvent = timeline[index].event
                                        return types.contains(event.type) && (code == nil || event.getIntegerValueField(.keyboardEventKeycode) == code)
                                    }
                                    guard press != nil || input.contact.is(\.wheel) && posted.contains(integersIn: indices) else { return nil }
                                    let clickState: Int64 =
                                        if let press, input.contact.is(\.button) { timeline[press].event.getIntegerValueField(.mouseEventClickState) } else { 1 }
                                    return (input.contact, HeldContact(clickState: clickState, route: route, path: Array(input.path.suffix(1))))
                                case .up:
                                    let first: Int? = indices.first { index in types.contains(timeline[index].event.type) }
                                    let released: Bool = first.map { index in posted.contains(index) } ?? (input.contact.is(\.wheel) && posted.contains(integersIn: indices))
                                    return released ? (input.contact, nil) : nil
                            }
                        }
                        held.withLock { contacts in
                            for (contact, hold) in updates where hold != nil || contacts[contact]?.route == route {
                                contacts[contact] = hold
                            }
                        }
                    }
                let (confirmed, restored) = try await route.post(timeline, to: process, from: source, clock: clock, didDispatch: didDispatch) {
                    (proving: (userData: ClosedRange<Int64>, stateID: Int64)?) async throws(ApplicationFailure) in
                    try await confirming(readBack, seen, route.kind, values, stills, fallback, processed, proving)
                }
                let notes: [StepOutcome.Attempt] = [missed, confirmed.note].compactMap(\.self)
                guard summoning else { return (confirmed.proof, restored, notes, confirmed.evidence) }
                let shown: Set<CGWindowID> = try hosted()
                if let fronts, shown.isStrictSubset(of: listed) {
                    _ = try await session.next({ change in change[case: \.frontmost] == false ? () : nil }, in: fronts, clock: clock)
                }
                let raised: Bool = try WindowServerConnection.frontProcess() == process
                activation =
                    switch (shown == listed, raised, ahead) {
                        case (false, true, _): .foreground
                        case (false, false, true): .restored(back: true)
                        case (_, _, _): activation
                    }
                return (shown == listed ? confirmed.proof : .change, restored, notes, nil)
            }
            switch attempt {
                case .success(let reached):
                    delivered = StepOutcome(
                        proof: reached.proof,
                        route: route,
                        tried: tried + reached.notes,
                        activation: activation,
                        evidence: reached.evidence,
                        restored: reached.restored ?? unrestored,
                    )
                case .failure(let failure)
                where ([\.refused, \.absent, \.noChangeSeen, \.systemShortcut, \.frontElsewhere, \.keyFocusElsewhere, \.covered, \.windowServer] as [PartialCaseKeyPath<ApplicationFailure.Reason>])
                    .contains(where: { (path: PartialCaseKeyPath<ApplicationFailure.Reason>) -> Bool in failure.reason.is(path) }):
                    tried.append(StepOutcome.Attempt(route: route.kind, failure: failure))
                    undelivered[route.kind] = failure.reason
                case .failure(let failure): thrown = failure
            }
        }
        if var delivered {
            let wheeled: Bool = if case .input(.wheel, _, .none, _, _, _, _, _) = action { true } else { false }
            let reported: Scroll? = try await wheeled && delivered.proof == .value ? scrolling(.reporting) : nil
            delivered.scrolled = reported?.scrolled ?? revealed
            delivered.resolved = resolution
            if let window = reported?.host ?? reported?.window { await session.invalidate(window: window) }
            return StepRun(outcome: delivered, generator: generator)
        }
        throw thrown ?? ApplicationFailure(subject: description, reason: .undelivered(routes: undelivered))
    }
}

extension ApplicationSession {
    // --- [ACTING]

    private struct ActionBatchOutcome: Sendable {
        let outcomes: [Result<ActionStep.StepOutcome, ApplicationFailure>]
        let state: InstanceState
        let diagnosis: PerformedAction.Diagnosis?
        let released: [ApplicationFailure]
        let completionFailure: ApplicationFailure?
    }

    @concurrent
    private nonisolated func act(
        _ steps: [ActionStep],
        stepping: @escaping @Sendable (_ index: Int) -> Void = { _ in },
        clock: some Clock<Duration> & Sendable = ContinuousClock(),
    ) async throws(ApplicationFailure) -> ActionBatchOutcome {
        await setActive()
        return try await step {
            [self] () async throws(ApplicationFailure) -> ActionBatchOutcome in
            let process: ProcessInstance = instance.process
            let started: Date = .now
            let began: (usage: Result<ResourceUsage, Errno>, load: Result<SystemLoad, HostFailure>) = (
                Result { () throws(Errno) in try ResourceUsage(of: process) }, Result { () throws(HostFailure) in try SystemLoad() },
            )
            guard let source = CGEventSource(stateID: .privateState) else { throw ApplicationFailure(subject: "private event source", reason: .refused) }
            let activity = ProcessInfo.processInfo.beginActivity(options: [.idleDisplaySleepDisabled, .userInitiated], reason: "Acting on process \(process.pid)")
            defer { ProcessInfo.processInfo.endActivity(activity) }
            let keyboardType: CGEventSourceKeyboardType = source.keyboardType
            let typing: Bool = steps.contains { step in
                switch step.action {
                    case .set, .input(.key, _, _, _, _, _, _, _): true
                    case .arrange, .press, .select, .replace, .input: false
                }
            }
            let (frames, doubleClick, delay, interval): ([CGDirectDisplayID: Duration], Duration, Duration, Duration) = await MainActor.run {
                let displayFrames: [CGDirectDisplayID: Duration] = Dictionary(
                    NSScreen.screens.compactMap { (screen: NSScreen) -> (CGDirectDisplayID, Duration)? in
                        guard let display = screen.cgDirectDisplayID, screen.minimumRefreshInterval > 0 else { return nil }
                        return (display, Duration.seconds(screen.minimumRefreshInterval))
                    }
                ) { first, _ in first }
                return (displayFrames, .seconds(NSEvent.doubleClickInterval), .seconds(NSEvent.keyRepeatDelay), .seconds(NSEvent.keyRepeatInterval))
            }
            let layout: @Sendable (Character, Set<Modifier>) -> [Stroke]? = if typing { try await KeyboardLayout.current(keyboardType: keyboardType).strokes(typing:holding:) } else { { _, _ in nil } }
            let environment: ActionStep.InputEnvironment = (
                layout: layout,
                frame: { (at: SIMD2<Double>?) throws(ApplicationFailure) -> Duration in
                    let point: CGPoint
                    if let at {
                        point = CGPoint(x: at.x, y: at.y)
                    } else {
                        var cursor: CGPoint = .zero
                        let answer: CGError = unsafe SLSGetCurrentCursorLocation(SLSMainConnectionID(), &cursor)
                        guard answer == .success else { throw ApplicationFailure(answer, subject: "pointer location") }
                        point = cursor
                    }
                    var count: UInt32 = 0
                    let counted: CGError = unsafe CGGetDisplaysWithPoint(point, 0, nil, &count)
                    var displays: [CGDirectDisplayID] = Array(repeating: kCGNullDirectDisplay, count: Int(count))
                    let listed: CGError = unsafe counted == .success ? CGGetDisplaysWithPoint(point, count, &displays, nil) : counted
                    let refresh: Duration? = displays.compactMap { display in frames[display] }.max()
                    let subject = "input at \(SIMD2<Double>(point.x, point.y).coordinates)"
                    return switch (listed, count, refresh) {
                        case (.success, 0, _): throw ApplicationFailure(subject: subject, reason: .outsideDisplays)
                        case (.success, _, .some(let refresh)): refresh
                        case (.success, _, .none): throw ApplicationFailure(subject: "frame interval of \(subject)", reason: .absent)
                        case (let refused, _, _): throw ApplicationFailure(refused, subject: subject)
                    }
                },
                doubleClick: doubleClick,
                keyRepeat: delay <= .zero || interval <= .zero ? nil : (delay: delay, interval: interval),
            )
            let clipboard: Int = await intern([Pasteboard.locator(of: .general)])[0]
            var outcomes: [Result<ActionStep.StepOutcome, ApplicationFailure>] = []
            let held = OSAllocatedUnfairLock(initialState: [Input.Contact: ActionStep.HeldContact]())
            var generator = SystemRandomNumberGenerator()
            let popUps = { () throws(ApplicationFailure) -> [CGWindowID] in
                let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, of: process.pid)
                return rows.filter { (row: InstanceState.Window) -> Bool in row.layer >= CGWindowLevelForKey(.popUpMenuWindow) }.map(\.number)
            }
            let executeStep = {
                (
                    step: ActionStep,
                    currentGenerator: SystemRandomNumberGenerator
                ) async -> Result<ActionStep.StepRun, ApplicationFailure> in
                let exits: AsyncStream<Message> = await self.messages(replaying: false)
                return await Result { () async throws(ApplicationFailure) in
                    try await Task.race(
                        { () async throws(ApplicationFailure) in
                            try await step.run(on: self, clipboard: clipboard, environment: environment, held: held, generator: currentGenerator, clock: clock)
                        },
                        until: { () async -> Result<ActionStep.StepRun, ApplicationFailure>? in
                            let exited = await exits.first { message in message[case: \.event]?.change.is(\.exited) == true }
                            guard exited != nil else { return nil }
                            return .failure(ApplicationFailure(subject: self.instance.application.name, reason: .system(.noSuchProcess)))
                        },
                    )
                }
            }
            var (previous, shown, opened, stopped): (AsyncStream<Message>?, [CGWindowID], [[CGWindowID]], ApplicationFailure?) = try (nil, popUps(), [], nil)
            for (index, step) in steps.enumerated() {
                stepping(index)
                let events = await messages()
                var ran = await executeStep(step, generator)
                let notOpen: Bool = if case .failure(let failure) = ran, failure.reason.is(\.notOpen) { true } else { false }
                let reopened: Result<Bool, ApplicationFailure>? =
                    if let previous, notOpen {
                        await Result { () async throws(ApplicationFailure) -> Bool in
                            try await next({ (change: InstanceEvent.Change) -> Void? in change[case: \.opened].map { _ in () } }, in: previous, clock: clock) != nil
                        }
                    } else {
                        nil
                    }
                if case .failure(let failure) = reopened {
                    stopped = failure
                    break
                }
                if case .success(true) = reopened {
                    ran = await executeStep(step, generator)
                }
                let outcome: Result<ActionStep.StepOutcome, ApplicationFailure>
                switch ran {
                    case .success(let completed):
                        generator = completed.generator
                        outcome = .success(completed.outcome)
                    case .failure(let failure):
                        outcome = .failure(failure)
                }
                let reason: ApplicationFailure.Reason? = if case .arrange = step.action { nil } else { outcome[case: \.failure]?.reason }
                let ended: ActionStep.StepOutcome.Proof? =
                    switch (reason == .unansweredMayHaveRun, reason == .system(.noSuchProcess) || reason == .cancelled && process.hasExited) {
                        case (true, _): .unanswered
                        case (_, true): .exit
                        case (false, false): nil
                    }
                let recorded: Result<ActionStep.StepOutcome, ApplicationFailure> =
                    ended.map { (proof: ActionStep.StepOutcome.Proof) -> Result<ActionStep.StepOutcome, ApplicationFailure> in .success(ActionStep.StepOutcome(proof: proof)) } ?? outcome
                outcomes.append(recorded)
                guard case .success(let delivery) = recorded, delivery.proof != .exit else { break }
                let after: [CGWindowID]
                do throws(ApplicationFailure) {
                    after = try popUps()
                } catch {
                    stopped = error
                    break
                }
                let added: [CGWindowID] = after.filter { number in !shown.contains(number) }
                (previous, shown, opened) = (events, after, opened + [added])
            }
            let released: [ApplicationFailure] = await withTaskCancellationShield { () async -> [ApplicationFailure] in
                var failures: [ApplicationFailure] = []
                let contacts: [Input.Contact: ActionStep.HeldContact] = held.withLock { contacts in exchange(&contacts, with: [:]) }
                for (contact, hold) in contacts {
                    let release = Input(contact: contact, path: hold.path, hold: .zero, modifiers: [], schedule: ActionStep.once, edges: [.up])
                    let posted: Result<ApplicationFailure?, ApplicationFailure> = await Result { () async throws(ApplicationFailure) -> ApplicationFailure? in
                        try await hold.route.post(
                            release.timeline(
                                doubleClick: environment.doubleClick,
                                keyRepeat: environment.keyRepeat,
                                frame: environment.frame,
                                layout: environment.layout,
                                clickState: hold.clickState,
                                using: &generator,
                            ),
                            to: process.pid,
                            from: source,
                            clock: clock,
                            observing: { _ in () },
                        ).restoration
                    }
                    failures += [posted[case: \.success] ?? posted[case: \.failure]].compactMap(\.self)
                }
                return failures
            }
            let open: Result<Set<CGWindowID>, ApplicationFailure> = if let stopped { .failure(stopped) } else { Result { () throws(ApplicationFailure) in try Set(popUps()) } }
            if case .success(let windows) = open {
                for (index, numbers) in opened.enumerated() where !numbers.isEmpty {
                    outcomes[index] = outcomes[index].map { outcome in
                        var stated = outcome
                        stated.popUps = numbers.map { number in ActionStep.StepOutcome.PopUp(window: number, closed: !windows.contains(number)) }
                        return stated
                    }
                }
            }
            let last: InstanceState = await update()
            let stalled: Bool = last[case: \.running].map { activity in activity.status != .responding } == true
            let missed: Bool = outcomes.contains { outcome in outcome[case: \.success].map { delivery in delivery.proof == .unanswered } ?? true }
            let diagnosis: PerformedAction.Diagnosis? =
                if stalled || missed {
                    PerformedAction.Diagnosis(
                        usage: EncodedResult(began.usage.flatMap { start in Result { () throws(Errno) in try ResourceUsage.Interval(since: start) } }),
                        powerAssertions: EncodedResult(Result { () throws(HostFailure) in try SystemSleep.assertions(of: process) }),
                        load: EncodedResult(began.load.flatMap { start in Result { () throws(HostFailure) in try SystemLoad.Interval(since: start) } }),
                        faults: EncodedResult(await faults(since: started)),
                    )
                } else {
                    nil
                }
            return ActionBatchOutcome(outcomes: outcomes, state: last, diagnosis: diagnosis, released: released, completionFailure: open[case: \.failure])
        }
    }

    // --- [PERFORMING]

    package nonisolated func arrangeWindow(at ref: Int, _ change: WindowHistory.Change, motion: ActionStep.WindowMotion = .immediate) async throws(ApplicationFailure) -> CGRect {
        try LoginSession.require("arranging a window")
        let step = ActionStep(arranging: change, at: ref, motion: motion)
        let batch = try await act([step])
        guard let frame = try batch.outcomes.first?.get().frame else { throw batch.completionFailure ?? ApplicationFailure(subject: step.description, reason: .absent) }
        return frame
    }

    package struct PerformedAction: Encodable, Sendable {
        struct Diagnosis: Encodable, Sendable {
            let usage: EncodedResult<ResourceUsage.Interval>
            let powerAssertions: EncodedResult<[String: [String]]>
            let load: EncodedResult<SystemLoad.Interval>
            let faults: EncodedResult<[LogEntry]>
        }

        let outcomes: [EncodedResult<ActionStep.StepOutcome>]
        let state: InstanceState
        let diagnosis: Diagnosis?
        let written: EncodedResult<[URL]>
        let pasteboard: EncodedResult<Pasteboard>?
        let frames: EncodedResult<[Recording.KeyFrame]>?
        let released: [ApplicationFailure]
    }

    package nonisolated func perform(
        steps: [ActionStep],
        record: Recording.Options?,
    ) async throws(ApplicationFailure) -> PerformedAction {
        try LoginSession.require("acting")
        let pid = instance.process.pid
        let changeCount: Int = NSPasteboard.general.changeCount
        let selectionBefore: String?
        do throws(ApplicationFailure) {
            selectionBefore = try AXUIElementCreateApplication(pid).elements(.focusedUIElement).first?.value(.selectedText)?.text
        } catch  where error.reason.is(\.notOpen) || error.reason.is(\.unanswered) || error.reason == .accessibility(.notImplemented) {
            selectionBefore = nil
        }
        let (hold, written) = try await FileEvent.written(await documentFiles) { () async throws(ApplicationFailure) in
            try await ForegroundGrant.shared.holding(
                excluding: { application in application.processIdentifier == pid },
                { () async in
                    guard let record else {
                        return (await Result { () async throws(ApplicationFailure) in try await act(steps) }, Result<[Recording.KeyFrame], ApplicationFailure>?.none, ApplicationFailure?.none)
                    }
                    return await self.record(record.source, keyFrames: record.keyFrameLimit, longestSide: record.longestSide, runBodyOnStreamFailure: true) {
                        (began: @escaping @Sendable (Int) -> Void) async throws(ApplicationFailure) in try await self.act(steps, stepping: began)
                    } as (Result<_, ApplicationFailure>, Result<[Recording.KeyFrame], ApplicationFailure>?, ApplicationFailure?)
                },
            )
        }
        let (outcome, frames, unrestored) = hold.value.get()
        let acted = try outcome.get()
        if let completionFailure = acted.completionFailure { throw completionFailure }
        let copied: Result<Pasteboard, ApplicationFailure>? =
            switch await Result(catching: { () async throws(ApplicationFailure) -> Pasteboard? in try await Pasteboard(.general, since: changeCount, writer: pid, selectionBefore: selectionBefore) }) {
                case .success(let read): read.map { (read: Pasteboard) -> Result<Pasteboard, ApplicationFailure> in .success(read) }
                case .failure(let failure): .failure(failure)
            }
        return PerformedAction(
            outcomes: acted.outcomes.map(EncodedResult.init),
            state: acted.state,
            diagnosis: acted.diagnosis,
            written: EncodedResult(written),
            pasteboard: copied.map(EncodedResult.init),
            frames: frames.map(EncodedResult.init),
            released: acted.released + [unrestored, hold.released].compactMap(\.self),
        )
    }
}
