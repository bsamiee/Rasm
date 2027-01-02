private import Algorithms
private import AsyncAlgorithms
internal import CasePaths
private import Concurrency
internal import CoreGraphics
private import Files
internal import Foundation
private import IdentifiedCollections
internal import InputMapping
private import Keyboard
internal import Observation
private import OrderedCollections
private import Pointer
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @dynamicMemberLookup nonisolated enum RecordingTarget: Sendable {
    case find
    case replace(UUID)
    case member(UUID, in: Trigger, assign: @MainActor (Trigger) -> Void)
    case append(ruleID: UUID)
    case macro(UUID)
}

@Observable final class InputSession {
    private nonisolated struct Match: Hashable, Sendable {
        let row: UUID
        let start: PhysicalEvent

        var device: Device.ID? { start.device.map(Device.ID.init(rawValue:)) }
    }

    private nonisolated enum Work: Sendable {
        case perform(Match, InputRouter<ActionValue>.Decision)
        case release(UUID?)
    }

    private struct OutputTime {
        let uptime: Duration
        let instant: ContinuousClock.Instant
        let date: Date

        init(sent: Duration? = nil) {
            let now = Duration.inputTime
            uptime = sent ?? now
            let offset = uptime - now
            instant = ContinuousClock.now.advanced(by: offset)
            date = Date.now.addingTimeInterval(offset / .seconds(1))
        }
    }

    private enum Effect {
        case usage(Usage.Outcome, Match, OutputTime? = nil)
        case enqueue(Work)
        case observe(InputRouter<ActionValue>.Decision)
        case sync(RuleContext)
        case interrupt
    }

    private struct State {
        private(set) var outcomes: [Match: Usage.Outcome] = [:]
        private var lastOutput: (row: UUID, action: ActionValue)?

        mutating func begin(_ match: Match, on decision: InputRouter<ActionValue>.Decision, delivered: [InputRouter<ActionValue>.Emission]) -> [Effect] {
            switch (decision.event.edge, outcomes[match]) {
            case (.cancel, _): return finish(match)
            case (_, nil) where decision.start == decision.event && !decision.isTerminal || chain(delivered, decision.emissions).contains(where: { $0.edge != .up && $0.edge != .cancel }):
                outcomes[match] = .began
                return [.usage(.began, match)]
            case (_, .some), (_, nil): return []
            }
        }

        mutating func finish(_ match: Match) -> [Effect] {
            switch outcomes.removeValue(forKey: match) {
            case .began?: [.usage(.cancelled, match)]
            case .committed?, .cancelled?, nil: []
            }
        }

        mutating func interrupt(_ device: UUID?) -> [Effect] {
            let pending = outcomes.keys.filter { device == nil || $0.start.device == device }
            return pending.flatMap { finish($0) } + [.enqueue(.release(device))] + (device == nil ? [.interrupt] : [])
        }

        mutating func complete(_ match: Match, emission: InputRouter<ActionValue>.Emission, decision: InputRouter<ActionValue>.Decision, at time: OutputTime, accepted: Bool) -> [Effect] {
            switch outcomes[match] {
            case .began? where accepted && emission.edge != .up && emission.edge != .cancel:
                let action = emission.output.action
                let opposite = lastOutput.flatMap { $0.action == action ? $0.row : nil }
                lastOutput = action.descriptor.opposite.map { (match.row, $0) }
                let commit = Usage.Outcome.committed(delay: time.uptime - decision.start.timestamp, opposite: opposite)
                outcomes[match] = commit
                return [.usage(commit, match, time)]
            case .began?, .committed?, .cancelled?, nil: return []
            }
        }
    }

    private func perform(_ effects: [Effect], in session: Session) {
        effects.forEach { effect in
            switch effect {
            case .usage(let outcome, let match, let sent) where session.store.snapshot[binding: match.row] != nil:
                session.usage.record(outcome, row: match.row, device: match.device, at: sent?.instant ?? .now, date: sent?.date ?? .now)
            case .usage: return
            case .enqueue(let work): actions.continuation.yield(work)
            case .observe(let decision): viewer.yield(decision)
            case .sync(let next):
                context = next
                router.context = next
                session.keyboard.update(next)
            case .interrupt: session.actions.interrupt()
            }
        }
    }

    nonisolated let contextSource: InputContextSource
    nonisolated let router: InputRouter<ActionValue>
    @ObservationIgnored weak var session: Session?
    @ObservationIgnored var controls: [Device.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var state = State()
    @ObservationIgnored private var held: OrderedDictionary<UUID, (ActionValue, ActionContext)> = [:]
    @ObservationIgnored private let actions = AsyncStream<Work>.makeStream()
    @ObservationIgnored private let viewer = Broadcast<InputRouter<ActionValue>.Decision>()
    @ObservationIgnored private var gestures: [Trigger: PhysicalEvent] = [:]
    @ObservationIgnored private var contacts = ContactCounter()
    @ObservationIgnored private var contactTimer: Task<Void, Never>?

    private var capture: (id: UUID, target: RecordingTarget, task: Task<Void, Never>)?
    var recording: UUID? { capture?.id }
    private(set) var lastInput: PhysicalEvent?
    private(set) var unboundGestures: Set<Trigger> = []
    private(set) var modifiers = CGEventFlags()
    private(set) var context = RuleContext()
    private(set) var preferences = RuleContext.Preferences()
    private var selection: UUID?

    var selectedRow: UUID? {
        get { selection.flatMap { session?.store.snapshot[binding: $0]?.id } }
        set { selection = newValue }
    }

    init() {
        let contextSource = InputContextSource()
        var options = InputRouter<ActionValue>.Options()
        options.projection = \.projection
        options.milliseconds = { Int64(Date.now.timeIntervalSince1970 * 1000) }
        self.contextSource = contextSource
        router = InputRouter(options, clock: SuspendingClock(), epoch: SuspendingClock().systemEpoch) { event, context in contextSource.located(event, in: context) }
    }

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        let settings = Observations { session.store.snapshot }
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                await settings.removeDuplicates().forEach { snapshot in
                    self.router.rules = snapshot
                    self.unboundGestures = Set(
                        self.gestures.compactMap { trigger, event -> Trigger? in
                            switch self.router.binding(for: event)?.disposition {
                            case nil, .pass?: trigger
                            case .consume?, .run?: nil
                            }
                        })
                }
            }
            group.addTask { await self.observeContext(in: session) }
            group.addTask { await self.observeDevices(in: session) }
            group.addTask { await self.observeControls(in: session) }
            group.addTask { await self.observeAxes(in: session) }
            group.addTask { @MainActor in
                await self.actions.stream.prefix { _ in !Task.isCancelled }.forEach { work in
                    switch work {
                    case .perform(let match, let decision): await self.perform(decision, for: match, in: session)
                    case .release(let device): await self.releaseOutputs(from: device, in: session)
                    }
                }
            }
            group.addTask { @MainActor in await self.router.outcomes.forEach { outcome in self.dispatch(outcome, in: session) } }
        }
        let ending = capture?.task
        unstick()
        await ending?.value
        actions.continuation.finish()
        await withTaskCancellationShield { await self.releaseOutputs(from: nil, in: session) }
        viewer.finish()
        self.session = nil
    }

    func watermark(through time: Duration) { settled()?.keyboard.advance(to: time) }

    func perform(_ decision: InputRouter<ActionValue>.Decision, delivered: [InputRouter<ActionValue>.Emission], sent: Duration) {
        switch (settled(), decision.event.edge) {
        case (let session?, .up) where decision.isTerminal, (let session?, .cancel),
            (let session?, .down) where decision.start == decision.event:
            viewer.yield(decision)
            enqueue(decision, delivered: delivered, sent: sent, in: session)
        case (let session?, _): enqueue(decision, delivered: delivered, sent: sent, in: session)
        case (nil, _): return
        }
    }

    // --- [RECORDING]

    func record(_ target: RecordingTarget) -> UUID {
        selectedRow = target.is(\.find) ? nil : selectedRow
        capture?.task.cancel()
        let id = UUID()
        let task = Task {
            let recorded = await Result { () async throws(CancellationError) in try await self.router.record() }
            self.finish(id, with: recorded)
        }
        capture = (id, target, task)
        session?.keyboard.recording(true)
        return id
    }

    func stopRecording() { stopRecording(recording) }

    func stopRecording(_ request: UUID?) {
        switch capture {
        case let active? where active.id == request:
            capture = nil
            active.task.cancel()
            session?.keyboard.recording(false)
        default: return
        }
    }

    func placeStop(_ frame: CGRect?, for id: UUID) { router.stopRegion = recording == id ? frame ?? .null : router.stopRegion }

    private func finish(_ id: UUID, with recorded: Result<InputRouter<ActionValue>.Recording, CancellationError>) {
        switch (capture, session, recorded) {
        case (let active?, let session?, .success(let recording)) where active.id == id: record(recording, for: active.target, in: session)
        case (let active?, _, _) where active.id == id: stopRecording()
        default: return
        }
    }

    private func record(_ recording: InputRouter<ActionValue>.Recording, for target: RecordingTarget, in session: Session) {
        let event = recording.event
        observe(recording.context, modifiers: event.modifiers)
        stopRecording()
        let flags = event.modifiers.match(required: event.modifiers, allowing: nil)?.matched ?? []
        let store = session.store
        let existing = recording.winner.flatMap { store.snapshot[binding: $0] }
        switch (target, existing) {
        case (.find, let row?): selectedRow = row.id
        case (.replace(let id), _):
            var row = store.snapshot[binding: id]
            row?.replaceTrigger(with: event.trigger)
            row?.required = flags
            store.snapshot[binding: id] = row
            selectedRow = row?.id ?? selectedRow
        case (.member(let id, let original, let assign), _):
            switch store.snapshot[binding: id]?.trigger {
            case original?: assign(event.trigger)
            default: return
            }
        case (.macro(let id), _) where store.macros.entries[id: id] == nil: return
        case (.macro(let id), let row?) where row.outputs.contains(where: { $0.action == .sequence(.init(rawValue: id)) }): selectedRow = row.id
        case (.macro, let row?):
            selectedRow = row.id
            session.navigation.present(.binding(row.id))
        case (.macro, nil), (.find, nil), (.append, _):
            let actions = target.macro.map { [TriggerBinding<ActionValue>.Output(action: .sequence(.init(rawValue: $0)))] } ?? []
            let row = TriggerBinding<ActionValue>(trigger: event.trigger, required: flags, outputs: actions)
            do throws(InputMappingError) {
                try store.snapshot.insert(row, into: target.append)
                selectedRow = row.id
                switch target {
                case .macro:
                    lastInput = event
                    return
                default: session.navigation.present(.binding(row.id))
                }
            } catch { session.report(error.message) }
        }
        lastInput = event
    }

    // --- [CURRENT_INPUT]

    func events(capacity: Int) -> AsyncStream<InputRouter<ActionValue>.Decision> {
        viewer.stream(bufferingPolicy: .bufferingNewest(capacity)) { [router] in
            router.reportsUnmatched = true
            return { router.reportsUnmatched = false }
        }
    }

    func binding(for trigger: Trigger, device: Device.ID) -> TriggerBinding<ActionValue>? {
        router.binding(for: PhysicalEvent(trigger: trigger, edge: .pulse, timestamp: .inputTime, device: device.rawValue, modifiers: modifiers))
    }

    func assign(_ assignment: VariableAssignment, edge: PhysicalEvent.Edge) {
        let current = router.assign(assignment, edge: edge)
        update { $0.variables = current.variables }
    }

    func unstick() {
        stopRecording()
        router.cancel()
        _ = settled()
    }

    func update(_ edit: (inout RuleContext) -> Void) {
        var updated = context
        edit(&updated)
        switch session {
        case let session?: perform(updated == context ? [] : [.sync(updated)], in: session)
        case nil: return
        }
    }

    func adopt(_ next: RuleContext.Preferences) {
        preferences = next
        update { $0.preferences = next }
    }

    // --- [CONTACTS]

    func receive(_ touching: [ContactCounter.Contact], from device: UInt64, at time: Duration, options: ContactCounter.Options) {
        contacts.options = options
        let counts = contacts.receive(touching, from: device, at: time)
        update { $0.contacts = counts }
        contactTimer = contactTimer ?? Task { await self.settleContacts() }
    }

    func clearContacts() {
        contactTimer.take()?.cancel()
        let counts = contacts.detach()
        update { $0.contacts = counts }
    }

    private func settleContacts() async {
        switch contacts.deadline {
        case nil: contactTimer = nil
        case let due?:
            do {
                let clock = SuspendingClock()
                try await clock.sleep(until: clock.systemEpoch.advanced(by: due))
                let counts = contacts.advance(to: due)
                update { $0.contacts = counts }
                await settleContacts()
            } catch { return }
        }
    }

    private func observe(_ current: RuleContext, modifiers flags: CGEventFlags) {
        modifiers = flags
        let variables = router.context.variables
        update { context in
            (context.buttons, context.fingers, context.variables) = (current.buttons, current.fingers, variables)
            (context.device, context.profile) = (current.device, current.profile)
            (context.region, context.display) = (current.region, current.display)
        }
    }

    // --- [DISPATCH]

    private func settled() -> Session? {
        session.map { session in
            router.drain().forEach { dispatch($0, in: session) }
            return session
        }
    }

    private func dispatch(_ outcome: InputRouter<ActionValue>.Outcome, in session: Session) {
        switch outcome {
        case .decided(let decision, let prior, let current):
            prior.forEach { submit($0, in: session) }
            observe(current, modifiers: decision.event.modifiers)
            submit(decision, physical: true, in: session)
        case .scheduled(let decisions):
            update { $0.variables = router.context.variables }
            decisions.forEach { submit($0, in: session) }
        case .interrupted(let device, let decisions):
            let current = router.context
            modifiers = device == nil ? [] : modifiers
            decisions.forEach { submit($0, in: session) }
            let effects = state.interrupt(device)
            update { context in
                (context.buttons, context.fingers, context.variables) = (current.buttons, current.fingers, current.variables)
                let retain = device != nil && context.device != device
                (context.device, context.profile) = retain ? (context.device, context.profile) : (nil, nil)
            }
            perform(effects, in: session)
        }
    }

    private func submit(_ decision: InputRouter<ActionValue>.Decision, physical: Bool = false, in session: Session) {
        let event = decision.event
        decision.delivery(physical: physical).forEach { effect in
            switch effect {
            case .resolve: session.keyboard.resolve(decision)
            case .replay: session.motion.replay(event, opening: decision.start)
            case .gesture(let bound):
                gestures[event.trigger] = event
                unboundGestures = bound ? unboundGestures.subtracting([event.trigger]) : unboundGestures.union([event.trigger])
            case .interrupt: session.keyboard.advance(to: event.timestamp, cancellingAt: event.timestamp)
            case .observe: viewer.yield(decision)
            }
        }
        enqueue(decision, in: session)
    }

    private func enqueue(_ decision: InputRouter<ActionValue>.Decision, delivered: [InputRouter<ActionValue>.Emission] = [], sent: Duration? = nil, in session: Session) {
        switch decision.bindingID {
        case nil: return
        case let row?:
            let match = Match(row: row, start: decision.event.edge == .pulse ? decision.event : decision.start)
            perform(state.begin(match, on: decision, delivered: delivered), in: session)
            let dispatch = OutputTime(sent: sent)
            delivered.forEach { result($0, in: $0.context(for: decision), match: match, decision: decision, at: dispatch, session: session) }
            switch decision.emissions.first {
            case nil where !decision.isTerminal || state.outcomes[match] == nil: return
            default: actions.continuation.yield(.perform(match, decision))
            }
        }
    }

    private func releaseOutputs(from device: UUID?, in session: Session) async {
        let presses = held.keys.reversed().filter { device == nil || held[$0]?.1.device == device }
        await presses.compactMap { held.removeValue(forKey: $0) }.async.forEach { action, context in
            var release = context
            release.edge = .cancel
            switch action {
            case .variable: return
            default: do throws(ActionError) { try await session.actions.perform(action, in: release) } catch where error.isCancelled {} catch { session.report(error) }
            }
        }
    }

    private func perform(_ decision: InputRouter<ActionValue>.Decision, for match: Match, in session: Session) async {
        await decision.emissions.async.forEach { emission in
            switch output(of: emission, in: decision, for: match) {
            case (let action, let context)?:
                let sent = OutputTime()
                let outcome = await Result { () async throws(ActionError) in
                    switch action {
                    case .variable: return
                    default: try await session.actions.perform(action, in: context)
                    }
                }
                result(emission, in: context, match: match, decision: decision, at: sent, refusal: outcome.failure?.localizedDescription, session: session)
                switch (outcome, emission.edge) {
                case (.success, .down): held[emission.press] = (action, context)
                case (.failure(let error), _) where !error.isCancelled: session.report(error)
                default: return
                }
            case nil: return
            }
        }
        perform(decision.isTerminal ? state.finish(match) : [], in: session)
    }

    private func output(of emission: InputRouter<ActionValue>.Emission, in decision: InputRouter<ActionValue>.Decision, for match: Match) -> (ActionValue, ActionContext)? {
        switch emission.edge {
        case .up, .cancel:
            held.removeValue(forKey: emission.press).map { action, context in
                var release = context
                release.edge = emission.edge
                return (action, release)
            }
        case _ where Task.isCancelled || state.outcomes[match] == nil: nil
        case .down, .pulse, .change: (emission.output.action, emission.context(for: decision))
        }
    }

    private func result(
        _ emission: InputRouter<ActionValue>.Emission, in context: ActionContext, match: Match, decision: InputRouter<ActionValue>.Decision, at sent: OutputTime, refusal: String? = nil,
        session: Session
    ) {
        let mapping = emission.output.action.descriptor.mapping
        let effects = state.complete(match, emission: emission, decision: decision, at: sent, accepted: refusal == nil && !Task.isCancelled)
        let event = PhysicalEvent(
            trigger: mapping.trigger ?? decision.start.trigger, edge: context.edge, timestamp: sent.uptime, modifiers: context.flags.union(mapping.modifiers), delta: mapping.delta,
            location: context.location)
        let observed = InputRouter<ActionValue>.Decision(
            bindingID: match.row, event: event, target: decision.target, route: decision.route, emissions: [emission], isVirtual: true, refusal: refusal, start: decision.start,
            isTerminal: decision.isTerminal)
        perform(effects + [.observe(observed)], in: session)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputRouter.Emission where Action == ActionValue {
    fileprivate func context(for decision: InputRouter<ActionValue>.Decision) -> ActionContext {
        let start = decision.start
        var event = decision.event
        event.trigger = trigger ?? event.trigger
        return ActionContext(
            press: press, edge: edge, target: decision.target, location: start.location ?? event.location, flags: output.flags.union(accompanying).union(modifiers ?? []), hold: output.hold,
            device: start.device, trigger: trigger ?? start.trigger, event: event)
    }
}

extension ActionValue {
    nonisolated var assignment: (name: String, value: VariableValue)? { self[case: \.variable].flatMap { assignment in assignment.down[case: \.set].map { (assignment.name, $0) } } }
}
