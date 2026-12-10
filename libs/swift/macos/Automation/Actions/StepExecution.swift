import AppKit
import Applications
@unsafe @preconcurrency import ApplicationServices.HIServices
import AsyncAlgorithms
import CasePathsCore
import Concurrency
import CoreGraphics
import Desktop
import Diagnostics
import Encoding
import Foundation
import KeyLayout
import Processes
import Synchronization
import System
import Trust
import WindowServer

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionStep {
    // --- [STEP_EXECUTION]

    struct StepRun: Sendable {
        let outcome: StepOutcome
        let generator: SystemRandomNumberGenerator
    }

    private enum PreparedStep {
        case completed(StepOutcome)
        case ready(
            planned: Plan,
            activation: ApplicationSession.ActivationState?,
            openedContainer: Int?,
            landing: HitTarget?,
            resolution: StepOutcome.Resolved?,
            revealed: StepOutcome.Scrolled?,
            unrestored: AutomationError?,
            aimed: Int?,
        )
    }

    func run(
        on session: ApplicationSession,
        clipboard: Int,
        environment: InputEnvironment,
        held: HeldContacts,
        generator initialGenerator: SystemRandomNumberGenerator,
        clock: some Clock<Duration> & Sendable,
        reaching: Bool = true,
    ) async throws(AutomationError) -> StepRun {
        var generator: SystemRandomNumberGenerator = initialGenerator
        if reaching {
            let references: [Int] =
                switch action {
                    case .arrange, .set(clipboard, _): []
                    case .input(_, let path, .none, _, _, _, _, _): path.compactMap { target in target[case: \.element] }
                    default: action.ref.map { ref in [ref] } ?? []
                }
            let closedChecks: [Result<Int?, AutomationError>] = await Array(
                references.async.map { ref async -> Result<Int?, AutomationError> in
                    do throws(AutomationError) {
                        try await session.perform(on: ref) { _ throws(AutomationError) -> Void in }
                        return .success(nil)
                    } catch  where error.reason.is(\.notOpen) {
                        return .success(ref)
                    } catch {
                        return .failure(error)
                    }
                }
            )
            let closed: [Int] = try closedChecks.map { check throws(AutomationError) in try check.get() }.compactMap(\.self)
            if !closed.isEmpty {
                let scoped = try await session.presenting(closed[...], clock: clock) { _ async throws(AutomationError) in
                    try await run(on: session, clipboard: clipboard, environment: environment, held: held, generator: generator, clock: clock, reaching: false)
                }
                let updated = scoped.value.outcome.with { outcome in
                    outcome.activation = scoped.activation ?? outcome.activation
                    outcome.restored = outcome.restored ?? scoped.restored
                }
                return StepRun(outcome: updated, generator: scoped.value.generator)
            }
        }
        let process: pid_t = session.instance.process.pid
        let connection = session.connection
        let catalog = WindowCatalog(connection: connection)
        let windowRecords = catalog.allWindows(options: [.spaces])
        let changes: AsyncStream<ApplicationSession.Message> = await session.messages()
        let placed: [Int: CGWindowID] = await session.placements()
        let hosted = { () throws(AutomationError) -> Set<CGWindowID> in
            let rows: [InstanceState.Window] = try InstanceState.Window.all(.optionOnScreenOnly, catalog: catalog)
            let served: [InstanceState.Window] = try rows.filter { (row: InstanceState.Window) throws(AutomationError) -> Bool in
                guard row.owner != process else { return true }
                do throws(Errno) {
                    return try ProcessResponsibility.responsible(for: row.owner) == process
                } catch {
                    throw AutomationError(subject: "responsible process of \(row.owner)", reason: .system(error))
                }
            }
            return Set(served.map(\.number))
        }
        let scrolling = { @Sendable (mode: Scrolling) async throws(AutomationError) -> Scroll? in
            guard case .input(.wheel(let by, let unit), let path, .none, _, _, _, _, _) = action, let target = path.first else { return nil }
            let allowed: Scrolling = unit == .pixel || mode != .writing ? mode : .reading
            return try await session.perform(on: target[case: \.element]) { element throws(AutomationError) in
                try Self.scroll(element, at: target[case: \.point], of: process, by: by, scrolling: allowed, windowRecords: windowRecords, catalog: catalog)
            }
        }
        let stepState: PreparedStep =
            switch action {
                case .arrange(let ref, let arrangement, let motion):
                    .completed(StepOutcome(proof: .value, frame: try await session.applyArrangement(arrangement, at: ref, motion: motion)))
                case .set(clipboard, let value):
                    try writeClipboard(value)
                case .press(let ref, _), .set(let ref, _), .select(let ref, _), .replace(let ref, _, _), .input(_, _, .some(let ref), _, _, _, _, _):
                    try await prepareTargetedStep(ref: ref, session: session, clock: clock)
                case .input(let contact, let path, .none, let hold, let modifiers, let schedule, let edges, let windows):
                    try await prepareInputStep(
                        contact: contact,
                        path: path,
                        hold: hold,
                        modifiers: modifiers,
                        schedule: schedule,
                        edges: edges,
                        windows: windows,
                        process: process,
                        session: session,
                        windowRecords: windowRecords,
                        catalog: catalog,
                        scrolling: scrolling,
                    )
            }
        let prepared:
            (
                planned: Plan,
                activation: ApplicationSession.ActivationState?,
                openedContainer: Int?,
                landing: HitTarget?,
                resolution: StepOutcome.Resolved?,
                revealed: StepOutcome.Scrolled?,
                unrestored: AutomationError?,
                aimed: Int?,
            )
        switch stepState {
            case .completed(let outcome):
                return StepRun(outcome: outcome, generator: generator)
            case .ready(let planned, let activation, let openedContainer, let landing, let resolution, let revealed, let unrestored, let aimed):
                prepared = (planned, activation, openedContainer, landing, resolution, revealed, unrestored, aimed)
        }
        let reading: @Sendable (NSAccessibility.Attribute) async throws(AutomationError) -> AttributeValue.Scalar? = { attribute async throws(AutomationError) in
            try await session.perform(on: action.ref) { element throws(AutomationError) in try element?.value(attribute)?.scalar }
        }
        let owner: pid_t? = try prepared.planned.window.flatMap { number throws(AutomationError) -> pid_t? in
            try InstanceState.Window.all(.optionIncludingWindow, catalog: catalog, relativeTo: number).first?.owner
        }
        let foreign: Bool = owner.map { owner in owner != process } == true
        let target = ApplicationSession.ActionTarget(window: foreign ? prepared.landing?.host ?? prepared.planned.window : prepared.planned.window, control: prepared.aimed, placed: placed)
        let pictured: Int? = await session.pictured(prepared.aimed, in: target.window)
        let heard = { @Sendable (change: InstanceEvent.Change) async -> StepOutcome.Evidence? in await session.evidence(of: change, target: target) }
        let confirming = {
            @Sendable (
                readBack: ReadBack,
                events: AsyncStream<ApplicationSession.Message>,
                kind: InputRoute.Kind,
                values: AsyncStream<Void>?,
                stills: (first: CGImage, second: CGImage)?,
                fallback: Bool,
                processed: (reports: AsyncStream<ApplicationSession.Processed>, idling: Bool)?,
                proving: (userData: ClosedRange<Int64>, stateID: Int64)?
            ) async throws(AutomationError) -> (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) in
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
                            { () async throws(AutomationError) -> StepOutcome.Evidence? in
                                try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline))
                            },
                            until: { () async -> Result<StepOutcome.Evidence?, AutomationError>? in
                                let idleResult = await Result { () async throws(AutomationError) in
                                    try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                                }
                                guard case .success(true) = idleResult else { return nil }
                                let drawnResult = await Result { () async throws(AutomationError) in
                                    try await session.still(pictured).didDraw(after: stills.first, stills.second)
                                }
                                return if case .success(true) = drawnResult { .success(StepOutcome.Evidence(ref: pictured, change: .drawn)) } else { nil }
                            },
                        )
                        if let found = fast { return (.change, found, nil) }
                    } else if let found = try await session.next(heard, in: events, clock: clock) {
                        return (.change, found, nil)
                    }
                    let drawn: Result<Bool, AutomationError>? =
                        if let pictured, let stills {
                            await Result { () async throws(AutomationError) in try await session.still(pictured).didDraw(after: stills.first, stills.second) }
                        } else {
                            nil
                        }
                    switch (drawn, fallback) {
                        case (.success(true), _): return (.change, StepOutcome.Evidence(ref: pictured, change: .drawn), nil)
                        case (_, true): throw AutomationError(subject: "\(kind)", reason: .noChangeSeen)
                        case (.failure(let failure), false): return (undrawn, nil, StepOutcome.Attempt(route: kind, failure: failure))
                        case (.success(false), false), (.none, false): return (undrawn, nil, nil)
                    }
                case .value(let attribute, let before, let after, let masked):
                    let deadline = started.advanced(by: messagingTimeout)
                    let idled: Bool = try await session.drained(idles, clock: clock, within: clock.now.duration(to: deadline))
                    func pollValue(_ current: AttributeValue.Scalar?) async throws(AutomationError) -> AttributeValue.Scalar? {
                        guard !idled, current?.states(after, masked: masked) != true, clock.now < deadline else { return current }
                        guard try await session.next(heard, in: events, clock: clock, within: clock.now.duration(to: deadline)) != nil else { return current }
                        return try await pollValue(reading(attribute))
                    }
                    let read = try await pollValue(reading(attribute))
                    switch (read?.states(after, masked: masked) == true, read == before) {
                        case (true, _): return (.value, nil, nil)
                        case (false, true): return (undrawn, nil, nil)
                        case (false, false): throw AutomationError(subject: "\(attribute.rawValue) after \(description)", reason: .readBack(read))
                    }
                case .position(let before):
                    let reached: [Double]? = try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(AutomationError) -> [Double] in
                        let first: [Double] = try await scrolling(.reading)?.position ?? before
                        let idled: Bool = try await first == before ? session.drained(idles, clock: clock, within: messagingTimeout) : false
                        let settled: [Double] = try await idled ? scrolling(.reading)?.position ?? before : first
                        guard settled == before, let values else { return settled }
                        let noticed: Result<[Double], AutomationError>? = await values.map { _ async -> Result<[Double], AutomationError> in
                            await Result { () async throws(AutomationError) in try await scrolling(.reading)?.position ?? before }
                        }.first { read -> Bool in read[case: \.success] != before }
                        return try noticed?.get() ?? before
                    }
                    let after: [Double] = reached ?? before
                    let moved: Bool = after != before && after.count == before.count
                    return (moved ? .value : undrawn, nil, nil)
            }
        }
        guard case .posting(let entry, let inputs, let readBack) = prepared.planned.plan else {
            let asked: ApplicationSession.ActivationState?? =
                switch prepared.planned.plan {
                    case .proven(.accepted):
                        try await Task.withTimeout(messagingTimeout, clock: clock) { () async throws(AutomationError) -> ApplicationSession.ActivationState? in
                            let subject = "waiting on \(session.instance.displayName)"
                            for await message in changes {
                                switch message {
                                    case .event(let event):
                                        if await session.evidence(of: event.change, target: target) != nil {
                                            return event.change[case: \.prompting].flatMap(\.activation)
                                        }
                                    case .failure(let failure): throw failure
                                    case .state(.failed(let failure)): throw failure
                                    case .state(.exited): throw AutomationError(subject: subject, reason: .system(.noSuchProcess))
                                    case .state, .observation: continue
                                }
                            }
                            return nil
                        }
                    case .proven, .answered, .opening, .posting: nil
                }
            let confirmed: (proof: StepOutcome.Proof, evidence: StepOutcome.Evidence?, note: StepOutcome.Attempt?) =
                switch prepared.planned.plan {
                    case .proven(let proof): (asked == nil ? proof : .change, nil, nil)
                    case .answered(let readBack): try await confirming(readBack, changes, .accessibility, nil, nil, false, nil, nil)
                    case .opening, .posting: (.change, nil, nil)
                }
            let outcome = StepOutcome(
                proof: confirmed.proof,
                tried: prepared.planned.tried + [confirmed.note].compactMap(\.self),
                activation: prepared.activation ?? asked.flatMap(\.self),
                scrolled: prepared.revealed,
                resolved: prepared.resolution,
                evidence: confirmed.evidence,
                openedContainer: prepared.openedContainer,
                restored: prepared.unrestored,
            )
            return StepRun(outcome: outcome, generator: generator)
        }
        let lifted: HeldContact? = inputs.count == 1 && inputs[0].edges == [.up] ? held.state.withLock { $0[inputs[0].contact] } : nil
        let below: Set<InputRoute.Kind> = Set(InputRoute.Kind.allCases.prefix { kind in kind != from && from != nil })
        let bars: [InstanceState.Window] = if foreign { try InstanceState.Activity.statusBars(in: InstanceState.Window.all(.optionAll, catalog: catalog)) } else { [] }
        let barred: Bool = prepared.planned.window.map { number in bars.contains { bar in bar.number == number } } == true
        let routes: [InputRoute] =
            lifted.map { lifted in [lifted.route] }
            ?? entry.fallbacks(window: prepared.planned.window).filter { route in !below.contains(route.kind) && !(foreign && route.kind == .focused) }
        let partial: Bool = inputs.contains { input in input.edges != Self.everyEdge }
        let (drawing, summoning): (Int?, Bool) =
            switch readBack {
                case .change: (barred ? nil : pictured, barred)
                case .posting, .value, .position: (nil, false)
            }
        let values: AsyncStream<Void>? = if case .position = readBack { session.notices(of: .valueChanged) } else { nil }
        let pressing: Bool = inputs.contains { input in input.contact.is(\.button) }
        let retryableReasons: [PartialCaseKeyPath<AutomationError.Reason>] = [\.refused, \.absent, \.noChangeSeen, \.systemShortcut, \.frontElsewhere, \.keyFocusElsewhere, \.covered, \.windowServer]
        func tryRoutes(
            _ remaining: ArraySlice<InputRoute>,
            tried: [StepOutcome.Attempt],
            undelivered: [InputRoute.Kind: AutomationError.Reason],
        ) async throws(AutomationError) -> StepOutcome {
            guard let route = remaining.first else {
                throw AutomationError(subject: description, reason: .undelivered(routes: undelivered))
            }
            let attempt = await Result {
                () async throws(AutomationError) -> (
                    proof: StepOutcome.Proof, restored: AutomationError?, notes: [StepOutcome.Attempt], evidence: StepOutcome.Evidence?, activation: ApplicationSession.ActivationState?
                ) in
                let timelineChunks = try inputs.map { input throws(AutomationError) in
                    (
                        input: input,
                        events: try input.timeline(
                            doubleClick: environment.doubleClick,
                            keyRepeat: environment.keyRepeat,
                            frame: environment.frame,
                            layout: environment.layout,
                            clickState: lifted?.clickState ?? 1,
                            using: &generator,
                        ),
                    )
                }
                let combined: (timeline: [(offset: Duration, event: CGEvent)], partials: [(input: Input, edge: Input.Edge, indices: Range<Int>)]) = timelineChunks.reduce(([], [])) { acc, chunk in
                    let shift: Duration = acc.timeline.last?.offset ?? .zero
                    let start = acc.timeline.count
                    let nextTimeline = acc.timeline + chunk.events.map { offset, event in (shift + offset, event) }
                    let nextPartial: [(input: Input, edge: Input.Edge, indices: Range<Int>)] =
                        if chunk.input.edges.count == 1, let edge = chunk.input.edges.first, !chunk.events.isEmpty {
                            [(chunk.input, edge, start..<nextTimeline.count)]
                        } else {
                            []
                        }
                    return (nextTimeline, acc.partials + nextPartial)
                }
                let listed: Set<CGWindowID> = try hosted()
                let fronted: pid_t? = try AutomationError.mapping { try ProcessSerial.frontProcess() }
                let ahead: Bool = summoning && fronted == process
                if summoning { try await ForegroundGrant.shared.permit(process).get() }
                let fronts: AsyncStream<ApplicationSession.Message>? = if ahead { await session.messages() } else { nil }
                let pointed: Input.Sample? = pressing ? inputs.first?.path.first : nil
                let under: HitTarget? = try pointed.flatMap { pointed throws(AutomationError) -> HitTarget? in
                    try prepared.landing.flatMap { landing throws(AutomationError) -> HitTarget? in
                        try Self.window(holding: pointed, of: process, among: [landing.number], windowRecords: windowRecords, catalog: catalog)
                    }
                }
                let corners = { (frame: CGRect?) -> [Double] in frame.map { frame in [frame.minX, frame.minY, frame.maxX, frame.maxY] } ?? [] }
                let landed: [Double] = corners(prepared.landing?.frame)
                let found: [Double] = corners(under?.frame)
                let unmoved: Bool = landed.count == found.count && zip(landed, found).allSatisfy { start, end in abs(start - end) <= 4 }
                guard prepared.landing == nil || pointed == nil || under?.number == prepared.landing?.number && unmoved else {
                    throw AutomationError(subject: "target under pointer", reason: .notOpen(nearest: []))
                }
                let captured: Result<(first: CGImage, second: CGImage), AutomationError>? =
                    if let drawing {
                        await Result { () async throws(AutomationError) in (try await session.still(drawing), try await session.still(drawing)) }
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
                let updates: [(Input.Contact, HeldContact?)] = combined.partials.map { input, edge, indices in
                    switch edge {
                        case .down:
                            let clickState: Int64 =
                                if input.contact.is(\.button), let first = indices.first {
                                    combined.timeline[first].event.getIntegerValueField(.mouseEventClickState)
                                } else {
                                    1
                                }
                            return (input.contact, HeldContact(clickState: clickState, route: route, path: Array(input.path.suffix(1))))
                        case .up:
                            return (input.contact, nil)
                    }
                }
                let onPosted: @Sendable () -> Void = {
                    guard !updates.isEmpty else { return }
                    held.state.withLock { contacts in
                        for (contact, hold) in updates where hold != nil || contacts[contact]?.route == route {
                            contacts[contact] = hold
                        }
                    }
                }
                let posted = try await route.post(
                    combined.timeline,
                    for: process,
                    connection: connection,
                    timeout: messagingTimeout,
                    cursorRestore: true,
                    matching: { proving async throws(AutomationError) in
                        try await confirming(readBack, seen, route.kind, values, stills, fallback, processed, proving)
                    },
                    onPosted: onPosted,
                )
                let notes: [StepOutcome.Attempt] = [missed, posted.proof.note].compactMap(\.self)
                guard summoning else { return (posted.proof.proof, posted.restored, notes, posted.proof.evidence, prepared.activation) }
                let shown: Set<CGWindowID> = try hosted()
                if let fronts, shown.isStrictSubset(of: listed) {
                    _ = try await session.next({ change in change[case: \.frontmost] == false ? () : nil }, in: fronts, clock: clock)
                }
                let raised: Bool = try AutomationError.mapping { try ProcessSerial.frontProcess() } == process
                let activation: ApplicationSession.ActivationState? =
                    switch (shown == listed, raised, ahead) {
                        case (false, true, _): .foreground
                        case (false, false, true): .restored(back: true)
                        case (_, _, _): prepared.activation
                    }
                return (shown == listed ? posted.proof.proof : .change, posted.restored, notes, nil, activation)
            }
            switch attempt {
                case .success(let reached):
                    return StepOutcome(
                        proof: reached.proof,
                        route: route,
                        tried: tried + reached.notes,
                        activation: reached.activation,
                        evidence: reached.evidence,
                        restored: reached.restored ?? prepared.unrestored,
                    )
                case .failure(let failure) where retryableReasons.contains(where: { path in failure.reason.is(path) }):
                    var nextUndelivered = undelivered
                    nextUndelivered[route.kind] = failure.reason
                    return try await tryRoutes(remaining.dropFirst(), tried: tried + [StepOutcome.Attempt(route: route.kind, failure: failure)], undelivered: nextUndelivered)
                case .failure(let failure):
                    throw failure
            }
        }
        let selectedRoutes = partial ? Array(routes.prefix(1)) : routes
        let deliveredOutcome = try await tryRoutes(selectedRoutes[...], tried: prepared.planned.tried, undelivered: [:])
        let wheeled: Bool = if case .input(.wheel, _, .none, _, _, _, _, _) = action { true } else { false }
        let reported: Scroll? = try await wheeled && deliveredOutcome.proof == .value ? scrolling(.reporting) : nil
        let finalOutcome = deliveredOutcome.with { outcome in
            outcome.scrolled = reported?.scrolled ?? prepared.revealed
            outcome.resolved = prepared.resolution
        }
        if let window = reported?.host ?? reported?.window { await session.invalidate(window: window) }
        return StepRun(outcome: finalOutcome, generator: generator)
    }

    private func writeClipboard(_ value: AttributeValue.Scalar) throws(AutomationError) -> PreparedStep {
        guard let text = value.text else { throw AutomationError(subject: "clipboard", reason: .invalidValue(value)) }
        try Pasteboard.write(text, to: .general)
        return .completed(StepOutcome(proof: .accepted))
    }

    private func prepareTargetedStep(
        ref: Int,
        session: ApplicationSession,
        clock: some Clock<Duration> & Sendable,
    ) async throws(AutomationError) -> PreparedStep {
        let pending: Result<Plan, AutomationError> = await Result { () async throws(AutomationError) in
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
            (containers: [Container]) async throws(AutomationError) -> (plan: Plan, shown: Int?) in
            switch (pending, opening) {
                case (.success(let read), .none): (read, nil)
                case (_, _): (try await session.plan(self, on: ref, presented: opening != nil), containers.last?.ref)
            }
        }
        let shownContainer = keeping ? presented.value.shown : nil
        let unchanged: Bool = shownContainer != nil && presented.activation == nil
        return .ready(
            planned: unchanged ? (presented.value.plan.window, .proven(.unchanged), []) : presented.value.plan,
            activation: presented.activation,
            openedContainer: shownContainer,
            landing: nil,
            resolution: nil,
            revealed: nil,
            unrestored: presented.restored,
            aimed: action.ref,
        )
    }

    private func prepareInputStep(
        contact: Input.Contact,
        path: [PointerTarget],
        hold: Duration,
        modifiers: Set<Modifier>,
        schedule: Input.Schedule,
        edges: Set<Input.Edge>,
        windows: [CGWindowID],
        process: pid_t,
        session: ApplicationSession,
        windowRecords: [WindowRecord],
        catalog: WindowCatalog,
        scrolling: @Sendable (Scrolling) async throws(AutomationError) -> Scroll?,
    ) async throws(AutomationError) -> PreparedStep {
        let scrolled: Scroll? = try await scrolling(from == nil || from == .accessibility ? .writing : .reading)
        if let proof = scrolled?.proof {
            if proof == .value, let window = scrolled?.host ?? scrolled?.window { await session.invalidate(window: window) }
            return .completed(StepOutcome(proof: proof, scrolled: scrolled?.scrolled))
        }
        let reachedChecks: [Result<(sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?), AutomationError>] = await Array(
            path.async.map { target async in
                await Result { () async throws(AutomationError) -> (sample: Input.Sample, window: CGWindowID?, tried: [StepOutcome.Attempt], scrolled: StepOutcome.Scrolled?) in
                    switch target {
                        case .point(let sample): (sample, nil, [], nil)
                        case .element(let ref): try await session.perform(on: ref) { element throws(AutomationError) in try Self.reach(element, at: ref, revealing: contact == .hover) }
                    }
                }
            }
        )
        let reachedSteps = try reachedChecks.map { check throws(AutomationError) in try check.get() }
        let samples: [Input.Sample] = reachedSteps.map(\.sample)
        let numbers: [CGWindowID] = windows + reachedSteps.compactMap(\.window)
        let tried: [StepOutcome.Attempt] = (scrolled?.tried ?? []) + reachedSteps.flatMap(\.tried)
        let revealed: StepOutcome.Scrolled? = reachedSteps.compactMap(\.scrolled).last
        let landing: HitTarget? = try samples.first.flatMap { start throws(AutomationError) in
            try Self.window(holding: start, of: process, among: numbers, windowRecords: windowRecords, catalog: catalog)
        }
        func findAimed(in hit: AXUIElement?) async throws(AutomationError) -> Int? {
            guard let hit else { return nil }
            for link in hit.ancestorChain {
                let current = try link.get()
                if let ref = await session.reference(of: current) { return ref }
            }
            return nil
        }
        let resolvedAimed = if let existing = action.ref { existing } else { try await findAimed(in: landing?.element) }
        let shown: CGWindowID? = landing?.number
        let keyed: Bool = contact.is(\.key) || contact.is(\.text) || contact == .modifiers
        let (focused, receiver): (CGWindowID?, pid_t?) =
            keyed
            ? try await session.perform(on: nil) { _ throws(AutomationError) -> (CGWindowID?, pid_t?) in
                let application = AXUIElement.application(for: process)
                do throws(AutomationError) {
                    return try (application.elements(.focusedWindow).first?.drawingWindowID, application.elements(.focusedUIElement).first?.actualProcess)
                } catch let failure where failure.reason.is(\.unanswered) || failure.reason.is(\.unansweredMayHaveRun) {
                    return (nil, nil)
                }
            }
            : (nil, nil)
        let window: CGWindowID? = scrolled?.window ?? shown ?? numbers.first ?? focused
        let input = Input(contact: contact, path: samples, hold: hold, modifiers: modifiers, schedule: schedule, edges: edges)
        guard let route = keyed ? InputRoute.process(receiver: receiver) : window.map(InputRoute.window(number:)) else {
            throw AutomationError(subject: description, reason: .absent)
        }
        let position: [Double] = scrolled?.position ?? []
        let readBack: ReadBack = position.isEmpty ? ReadBack(contact: contact, edges: edges) : .position(before: position)
        let served: Bool = landing.map { landing in landing.owner != process && landing.element != nil } == true
        let fronted: pid_t? = try AutomationError.mapping { try ProcessSerial.frontProcess() }
        let plain: Bool =
            (from == .accessibility || served && fronted != process) && contact == .button(.left) && samples.count == 1
            && edges == Self.everyEdge && schedule.count == 1 && modifiers.isEmpty && hold == .zero
        let pressing = { (start: AXUIElement) throws(AutomationError) -> (element: AXUIElement, pressable: Bool, role: NSAccessibility.Role?)? in
            for link in start.ancestorChain {
                let current: AXUIElement = try link.get()
                let role: NSAccessibility.Role? = current.role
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
        let pressed: Plan? =
            if let meant, let named {
                try await ActionStep(action: .press(ref: named, action: .press), from: from).plan(
                    on: meant,
                    presented: false,
                    catalog: catalog,
                    windowRecords: windowRecords,
                )
            } else {
                nil
            }
        let answered: Bool = pressed.map { pressed in pressed.plan.is(\.proven) || pressed.plan.is(\.answered) } == true
        let planResult: Plan =
            if let pressed, !pressed.plan.is(\.opening) {
                (pressed.window ?? window, pressed.plan, tried + pressed.tried)
            } else {
                (window, .posting(route: route, inputs: [input], readBack: readBack), tried)
            }
        return .ready(
            planned: planResult,
            activation: nil,
            openedContainer: nil,
            landing: landing,
            resolution: answered ? named.map { ref in StepOutcome.Resolved(ref: ref, effect: effect) } : nil,
            revealed: revealed,
            unrestored: nil,
            aimed: resolvedAimed,
        )
    }
}
