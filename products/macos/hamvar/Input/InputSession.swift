private import Algorithms
private import AsyncAlgorithms
private import Concurrency
internal import CoreGraphics
internal import Foundation
private import HIDDevices
private import IdentifiedCollections
internal import InputMapping
private import Keyboard
internal import Observation
private import OrderedCollections
private import Pointer
private import Tagged

// --- [TYPES] ---------------------------------------------------------------------------

@Observable final class InputSession {
    private nonisolated struct Match: Hashable, Sendable {
        let row: UUID
        let opening: NormalizedInput

        var device: Device.ID? { opening.device.map(Device.ID.init(rawValue:)) }
    }

    private nonisolated enum Work: Sendable {
        case perform(Match, InputDecision<ActionValue>)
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

    nonisolated let router = InputRouter()
    @ObservationIgnored weak var session: Session?
    @ObservationIgnored var controls: [Device.ID: Task<Void, Never>] = [:]
    @ObservationIgnored private var outcomes: [Match: Usage.Outcome] = [:]
    @ObservationIgnored private var held: OrderedDictionary<UUID, (ActionValue, ActionContext)> = [:]
    @ObservationIgnored private var lastOutput: (row: UUID, action: ActionValue)?
    @ObservationIgnored private let actions = AsyncStream<Work>.makeStream()
    @ObservationIgnored private var batch: [InputRouter.Delivery] = []
    @ObservationIgnored private var gestures: [InputTrigger: NormalizedInput] = [:]

    private var capture: (id: UUID, target: RecordingTarget)?
    var recording: UUID? { capture?.id }
    private(set) var lastInput: NormalizedInput?
    private(set) var unboundGestures: Set<InputTrigger> = []
    private(set) var modifiers = CGEventFlags()
    private(set) var context = InputContext()
    var selectedRow: UUID?

    // --- [LIFETIME]

    func run(in session: Session) async {
        self.session = session
        batch.reserveCapacity(session.devices.timing.capacity)
        let settings = Observations {
            let preferences = session.store.preferences
            return RuleSnapshot(rules: preferences.bindings.rules, timing: preferences.input.timing)
        }
        await withDiscardingTaskGroup { group in
            group.addTask { @MainActor in
                await settings.removeDuplicates().forEach { snapshot in
                    self.router.configure(snapshot)
                    session.keyboard.update(snapshot)
                    self.unboundGestures = Set(
                        self.gestures.compactMap { trigger, event -> InputTrigger? in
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
            group.addTask { @MainActor in await self.router.changes.forEach { _ in self.drain(in: session) } }
        }
        unstick()
        actions.continuation.finish()
        await withTaskCancellationShield { await self.releaseOutputs(from: nil, in: session) }
        router.viewer.finish()
        self.session = nil
    }

    func route(_ event: NormalizedInput) { router.send(event) }
    func receive(_ event: NormalizedInput) { router.receive(event) }
    func perform(_ decision: InputDecision<ActionValue>, delivered: [InputEmission<ActionValue>], sent: Duration) { router.perform(decision, delivered: delivered, sent: sent) }
    func interrupt(at time: Duration) { router.interrupt(at: time) }
    func watermark(through time: Duration) { router.watermark(through: time) }

    // --- [RECORDING]

    func record(_ target: RecordingTarget) -> UUID {
        switch target {
        case .find: selectedRow = nil
        default: break
        }
        let id = UUID()
        capture = (id, target)
        router.record(id)
        session?.keyboard.recording(true)
        return id
    }

    func stopRecording() {
        switch capture.take() {
        case .some:
            router.record(nil)
            session?.keyboard.recording(false)
        case nil: break
        }
    }

    private func recorded(_ event: NormalizedInput, winner: UUID?, for target: RecordingTarget, in session: Session) {
        stopRecording()
        let flags = event.modifiers.match(required: event.modifiers, allowing: nil)?.matched ?? []
        let settings = session.store
        let existing = winner.flatMap { settings.preferences.bindings[row: $0] }
        switch (target, existing) {
        case (.find, let row?): selectedRow = row.id
        case (.replace(let id), _):
            switch settings.preferences.bindings[row: id] {
            case var row?:
                row.replaceTrigger(with: event.trigger)
                row.required = flags
                settings.preferences.bindings[row: id] = row
                selectedRow = id
            case nil: break
            }
        case (.member(let id, let original, let assign), _):
            switch settings.preferences.bindings[row: id]?.trigger {
            case original?: assign(event.trigger)
            default: return
            }
        case (.macro(let id), _) where settings.preferences.macros.entries[id: id] == nil: break
        case (.macro(let id), let row?) where row.outputs.contains(where: { $0.action == .sequence(id) }): selectedRow = row.id
        case (.macro, let row?):
            selectedRow = row.id
            session.navigation.present(.binding(row.id))
        case (.macro(let id), nil):
            let row = InputBinding(trigger: event.trigger, required: flags, outputs: [InputOutput<ActionValue>(action: .sequence(id))])
            selectedRow = settings.preferences.bindings.add(row, to: nil)
        case (.find, nil), (.append, _):
            let group: UUID? =
                switch target {
                case .append(let id): id
                default: nil
                }
            let row = InputBinding<ActionValue>(trigger: event.trigger, required: flags)
            switch settings.preferences.bindings.add(row, to: group) {
            case let id?:
                selectedRow = id
                session.navigation.present(.binding(id))
            case nil: break
            }
        }
        lastInput = event
    }

    // --- [CURRENT INPUT]

    func events() -> AsyncStream<InputDecision<ActionValue>> { router.events(capacity: session?.devices.timing.capacity ?? Devices.Timing().capacity) }

    func binding(for trigger: InputTrigger, device: Device.ID) -> InputBinding<ActionValue>? {
        router.binding(for: NormalizedInput(trigger: trigger, edge: .pulse, timestamp: .inputTime, device: device.rawValue, modifiers: modifiers))
    }

    func setVariable(_ name: String, to value: Int) { update { $0.variables[name] = value } }
    func matches(_ condition: InputCondition) -> Bool { condition.matches(context) }

    func unstick() {
        stopRecording()
        router.cancel()
        switch session {
        case let session?: drain(in: session)
        case nil: break
        }
    }

    func update(profiles: Profiles? = nil, _ edit: (inout InputContext) -> Void) {
        var updated = context
        edit(&updated)
        switch session {
        case let session? where updated != context || profiles != nil:
            context = updated
            router.update(updated, profiles: profiles ?? session.store.preferences.profiles)
            session.keyboard.update(updated)
        default: break
        }
    }

    private func observe(_ current: InputContext, modifiers flags: CGEventFlags) {
        modifiers = flags
        update { context in
            (context.buttons, context.fingers) = (current.buttons, current.fingers)
            (context.device, context.profile) = (current.device, current.profile)
            (context.region, context.display) = (current.region, current.display)
        }
    }

    // --- [DISPATCH]

    private func drain(in session: Session) { router.drain(into: &batch) { dispatch($0, in: session) } }

    private func dispatch(_ delivery: InputRouter.Delivery, in session: Session) {
        switch delivery {
        case .recorded(let id, let event, let current, let winner, let settlement):
            switch settlement {
            case let decision?: session.keyboard.resolve(decision)
            case nil: break
            }
            switch capture {
            case let active? where active.id == id:
                observe(current, modifiers: event.modifiers)
                recorded(event, winner: winner, for: active.target, in: session)
            default: break
            }
        case .context(let current, let flags): observe(current, modifiers: flags)
        case .progress(let time): session.keyboard.advance(to: time)
        case .service(let decision, let delivered, let sent):
            switch decision.event.edge {
            case .up where decision.isTerminal, .cancel: router.viewer.yield(decision)
            case .down where decision.opening == decision.event: router.viewer.yield(decision)
            default: break
            }
            enqueue(decision, delivered: delivered, sent: sent, in: session)
        case .due(let decisions): decisions.forEach { submit($0, in: session) }
        case .input(let decision, let prior, let current, let stroke):
            prior.forEach { submit($0, in: session) }
            let event = decision.event
            switch current {
            case let current?: observe(current, modifiers: event.modifiers)
            case nil: break
            }
            submit(decision, physical: true, in: session)
            stroke.dropLast().forEach { submit($0, in: session) }
            switch stroke.last {
            case let sample?: submit(sample, physical: true, in: session)
            case nil: break
            }
        case .interrupted(let device, let current, let recording, let decisions, let dropped):
            switch recording {
            case let id? where id == capture?.id: stopRecording()
            default: break
            }
            switch device {
            case nil:
                modifiers = []
                session.actions.interrupt()
            case .some: break
            }
            decisions.forEach { submit($0, in: session) }
            let ended = outcomes.keys.filter { device == nil || $0.opening.device == device }
            ended.forEach { finish($0, in: session) }
            actions.continuation.yield(.release(device))
            update { context in
                (context.buttons, context.fingers) = (current.buttons, current.fingers)
                let retain = device != nil && context.device != device
                (context.device, context.profile) = retain ? (context.device, context.profile) : (nil, nil)
            }
            switch dropped {
            case 0: break
            default: session.report(DeviceError.inputLost)
            }
        }
    }

    private func submit(_ decision: InputDecision<ActionValue>, physical: Bool = false, in session: Session) {
        let event = decision.event
        switch (event.trigger, decision.route, event.edge) {
        case (.key, _, _): session.keyboard.resolve(decision)
        case (_, .replay, _): session.motion.replay(event, opening: decision.opening)
        case (.gesture, _, .down), (.gesture, _, .pulse), (.gesture, _, .change):
            gestures[event.trigger] = event
            switch decision.route {
            case .pass: unboundGestures.insert(event.trigger)
            case .consume, .deferInput: unboundGestures.remove(event.trigger)
            case .replay: break
            }
        default: break
        }
        switch decision.route {
        case _ where physical && decision.interruptsPress:
            session.keyboard.advance(to: event.timestamp, cancellingAt: event.timestamp)
            router.viewer.yield(decision)
        case _ where physical || decision.route == .replay: router.viewer.yield(decision)
        default: break
        }
        enqueue(decision, in: session)
    }

    private func finish(_ match: Match, in session: Session) {
        switch outcomes.removeValue(forKey: match) {
        case .began?: session.usage.record(.cancelled, row: match.row, device: match.device)
        default: break
        }
    }

    private func enqueue(_ decision: InputDecision<ActionValue>, delivered: [InputEmission<ActionValue>] = [], sent: Duration? = nil, in session: Session) {
        switch decision.row {
        case let row?:
            let event = decision.event
            let match = Match(row: row, opening: event.edge == .pulse ? event : decision.opening)
            let starting = decision.opening == event && !decision.isTerminal
            let fires = chain(delivered, decision.emissions).contains { $0.edge != .up && $0.edge != .cancel }
            switch (event.edge, outcomes[match]) {
            case (.cancel, _): finish(match, in: session)
            case (_, nil) where starting || fires:
                outcomes[match] = .began
                session.usage.record(.began, row: row, device: match.device)
            default: break
            }
            switch sent {
            case let time? where !delivered.isEmpty:
                let dispatch = OutputTime(sent: time)
                delivered.forEach { result($0, in: $0.context(for: decision), match: match, decision: decision, at: dispatch, session: session) }
            default: break
            }
            switch decision.emissions.first {
            case nil where !decision.isTerminal || outcomes[match] == nil: break
            default: actions.continuation.yield(.perform(match, decision))
            }
        default: break
        }
    }

    private func releaseOutputs(from device: UUID?, in session: Session) async {
        let presses = held.keys.reversed().filter { device == nil || held[$0]?.1.device == device }
        await presses.compactMap { held.removeValue(forKey: $0) }.async.forEach { action, context in
            var release = context
            release.edge = .cancel
            do throws(ActionError) { try await session.actions.perform(action, in: release) } catch .cancelled {} catch { session.report(error) }
        }
    }

    private func perform(_ decision: InputDecision<ActionValue>, for match: Match, in session: Session) async {
        await decision.emissions.async.forEach { emission in
            let action: ActionValue
            var context: ActionContext
            switch emission.edge {
            case .up, .cancel:
                switch held.removeValue(forKey: emission.press) {
                case let previous?:
                    (action, context) = previous
                    context.edge = emission.edge
                case nil: return
                }
            case _ where Task.isCancelled || outcomes[match] == nil: return
            case .down, .pulse, .change:
                action = emission.output.action
                context = emission.context(for: decision)
            }
            let sent = OutputTime()
            let refusal: String?
            do throws(ActionError) {
                try await session.actions.perform(action, in: context)
                refusal = nil
                switch emission.edge {
                case .down: held[emission.press] = (action, context)
                default: break
                }
            } catch .cancelled { refusal = ActionError.cancelled.localizedDescription } catch {
                refusal = error.localizedDescription
                session.report(error)
            }
            result(emission, in: context, match: match, decision: decision, at: sent, refusal: refusal, session: session)
        }
        switch outcomes[match] {
        case .some where decision.isTerminal: finish(match, in: session)
        default: break
        }
    }

    private func result(
        _ emission: InputEmission<ActionValue>, in context: ActionContext, match: Match, decision: InputDecision<ActionValue>, at sent: OutputTime, refusal: String? = nil, session: Session
    ) {
        let action = emission.output.action
        switch outcomes[match] {
        case .began? where refusal == nil && emission.edge != .up && emission.edge != .cancel && !Task.isCancelled:
            let opposite = lastOutput.flatMap { $0.action == action ? $0.row : nil }
            lastOutput = action.opposite.map { (match.row, $0) }
            let commit = Usage.Outcome.committed(delay: sent.uptime - decision.opening.timestamp, opposite: opposite)
            outcomes[match] = commit
            session.usage.record(commit, row: match.row, device: match.device, at: sent.instant, date: sent.date)
        default: break
        }
        let event = action.generated(by: context, at: sent.uptime, from: decision.opening)
        router.viewer.yield(
            InputDecision(
                row: match.row, event: event, target: decision.target, route: decision.route, emissions: [emission], isVirtual: true, refusal: refusal, opening: decision.opening,
                isTerminal: decision.isTerminal))
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputEmission where Action == ActionValue {
    fileprivate func context(for decision: InputDecision<ActionValue>) -> ActionContext {
        let opening = decision.opening
        return ActionContext(
            press: press, edge: edge, target: decision.target, location: opening.location ?? decision.event.location, modifiers: output.modifiers, hold: output.hold, device: opening.device,
            trigger: opening.trigger)
    }
}

extension ActionValue {
    nonisolated var emittedTrigger: InputTrigger? {
        switch self {
        case .usage(let page, let usage): .key(page: page, usage: usage)
        case .click(let button, _): .button(button)
        default: nil
        }
    }

    fileprivate func generated(by context: ActionContext, at time: Duration, from opening: NormalizedInput) -> NormalizedInput {
        var event = NormalizedInput(trigger: emittedTrigger ?? opening.trigger, edge: context.edge, timestamp: time, modifiers: CGEventFlags(context.modifiers), location: context.location)
        switch self {
        case .move(let delta): (event.trigger, event.delta) = (.movement, delta)
        case .scroll(let delta): (event.trigger, event.delta) = (.wheel(abs(delta.x) > abs(delta.y) ? .horizontal : .vertical), delta)
        case .modifiers(let flags), .sticky(let flags): event.modifiers.formUnion(CGEventFlags(flags))
        case .key(let chord):
            event.modifiers.formUnion(CGEventFlags(chord.modifiers))
            event.trigger =
                switch chord.key {
                case .code(let code): .keyCode(code)
                case .special(let key): .keyCode(key.codes.key)
                case .character: opening.trigger
                }
        default: break
        }
        return event
    }
}
