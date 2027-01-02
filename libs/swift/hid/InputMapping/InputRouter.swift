internal import Concurrency
public import CoreGraphics
internal import DequeModule
public import Foundation
internal import Pointer
internal import Synchronization

// --- [TYPES] ---------------------------------------------------------------------------

extension PhysicalEvent {
    public enum Route: String, CaseIterable, Codable, Sendable {
        case pass
        case consume
        case deferInput
        case replay
    }
}

extension InputRouter {
    public struct Emission: Codable, Hashable, Sendable {
        public let output: TriggerBinding<Action>.Output
        public let edge: PhysicalEvent.Edge
        public let press: UUID
        public let trigger: Trigger?
        private let snapshot: UInt64?
        private let carried: UInt64

        public init(output: TriggerBinding<Action>.Output, edge: PhysicalEvent.Edge, press: UUID = UUID(), trigger: Trigger? = nil, modifiers: CGEventFlags? = nil, accompanying: CGEventFlags = []) {
            (self.output, self.edge, self.press, self.trigger) = (output, edge, press, trigger)
            (snapshot, carried) = (modifiers?.rawValue, accompanying.rawValue)
        }

        public var modifiers: CGEventFlags? { snapshot.map(CGEventFlags.init(rawValue:)) }
        public var accompanying: CGEventFlags { CGEventFlags(rawValue: carried) }

        func carrying(_ flags: CGEventFlags) -> Self { Self(output: output, edge: edge, press: press, trigger: trigger, modifiers: modifiers, accompanying: accompanying.union(flags)) }

        func replacingAction<Other>(with action: Other) -> InputRouter<Other>.Emission {
            InputRouter<Other>.Emission(output: output.replacingAction(with: action), edge: edge, press: press, trigger: trigger, modifiers: modifiers, accompanying: accompanying)
        }
    }

    public struct Decision: Codable, Hashable, Sendable {
        public let bindingID: UUID?
        public private(set) var event: PhysicalEvent
        public let target: ActionTarget
        public private(set) var route: PhysicalEvent.Route
        public private(set) var emissions: [Emission]
        public let isVirtual: Bool
        public let refusal: String?
        public let start: PhysicalEvent
        private var captured: UInt64
        public var mandatory: CGEventFlags { CGEventFlags(rawValue: captured) }
        public private(set) var isTerminal: Bool
        public let interruptsPress: Bool

        public init(
            bindingID: UUID? = nil, event: PhysicalEvent, target: ActionTarget, route: PhysicalEvent.Route, emissions: [Emission], isVirtual: Bool = false, refusal: String? = nil,
            start: PhysicalEvent? = nil, mandatory: CGEventFlags = [], isTerminal: Bool? = nil, interruptsPress: Bool? = nil
        ) {
            (self.bindingID, self.event, self.target, self.route, self.emissions) = (bindingID, event, target, route, emissions)
            (self.isVirtual, self.refusal, self.start) = (isVirtual, refusal, start ?? event)
            captured = mandatory.rawValue
            let endsInteraction =
                switch event.edge {
                case .down: false
                case .change: self.start.edge != .down
                case .pulse, .up, .cancel: true
                }
            self.isTerminal = isTerminal ?? (route != .deferInput && endsInteraction)
            self.interruptsPress = !isVirtual && (interruptsPress ?? (event.interruptsPress && (route != .consume || !emissions.isEmpty)))
        }

        public func compactMap<Other>(_ transform: (Emission) -> Other?) -> InputRouter<Other>.Decision {
            InputRouter<Other>.Decision(
                bindingID: bindingID, event: event, target: target, route: route, emissions: emissions.compactMap { emission in transform(emission).map(emission.replacingAction) },
                isVirtual: isVirtual, refusal: refusal, start: start, mandatory: mandatory, isTerminal: isTerminal, interruptsPress: interruptsPress)
        }

        func selecting(_ chosen: [Emission], isTerminal ends: Bool? = nil) -> Self {
            var next = self
            (next.emissions, next.isTerminal) = (chosen, ends ?? isTerminal)
            return next
        }

        func answering(_ input: PhysicalEvent, routing choice: PhysicalEvent.Route? = nil) -> Self {
            var next = self
            (next.event, next.route) = (input, choice ?? route)
            return next
        }

        func suppressing(_ flags: CGEventFlags) -> Self {
            var next = self
            next.captured |= flags.rawValue
            return next
        }
    }
}

public final class InputRouter<Action: Codable & Hashable & Sendable>: Sendable {
    public struct Options: Sendable {
        public var capacity = 256
        public var milliseconds: (@Sendable () -> Int64)?
        public var projection: @Sendable (Action) -> ActionProjection = { _ in .effect }

        public init() {}
    }

    public enum Outcome: Sendable {
        case decided(Decision, prior: [Decision], context: RuleContext)
        case scheduled([Decision])
        case interrupted(device: UUID?, decisions: [Decision])

        fileprivate var idleMotion: PhysicalEvent.Source? {
            switch self {
            case .decided(let decision, let prior, _) where prior.isEmpty && decision.bindingID == nil && decision.route == .pass && decision.emissions.isEmpty && decision.event.trigger == .movement:
                PhysicalEvent.Source(decision.event)
            case .decided, .scheduled, .interrupted: nil
            }
        }
    }

    public struct Recording: Sendable {
        public let event: PhysicalEvent
        public let context: RuleContext
        public let winner: UUID?
    }

    private struct Outcomes: AsyncSequence, Sendable {
        struct AsyncIterator: AsyncIteratorProtocol {
            let router: InputRouter

            mutating func next(isolation actor: isolated (any Actor)?) async -> Outcome? { await router.next(isolation: actor) }
        }

        let router: InputRouter

        func makeAsyncIterator() -> AsyncIterator { AsyncIterator(router: router) }
    }

    private struct Capture: Sendable {
        let result: Deferred<Recording, CancellationError>
        let start: Duration
        var stop: CGRect

        func passes(_ event: PhysicalEvent) -> Bool {
            switch (event.trigger, event.edge) {
            case _ where event.timestamp < start: true
            case (.button(.left), .down), (.gesture(.click, _), .down), (.gesture(.tap, 1), .pulse): event.location.map(stop.contains) == true
            case (.button(.left), .up), (.gesture(.click, _), .up): true
            default: false
            }
        }
    }

    private struct Ending: Sendable {
        let result: Deferred<Recording, CancellationError>
        let outcome: Result<Recording, CancellationError>

        func publish() { result.resolve(with: outcome) }
    }

    private enum Step: Sendable {
        case ready(Outcome)
        case idle
        case timed(Duration)
    }

    private struct State {
        var pipeline: Pipeline<Action>
        var queue: Deque<Outcome>
        let locating: @Sendable (PhysicalEvent, RuleContext) -> RuleContext
        let milliseconds: (@Sendable () -> Int64)?
        var context = RuleContext()
        var pointer: CGPoint?
        var recording: Capture?
        var finished: Ending?
        var suppressed: Set<PhysicalEvent.Source> = []
        var buttons: [PhysicalEvent.Source: MouseButton] = [:]
        var contacts: [PhysicalEvent.Source: Int] = [:]
        var drawings: [PhysicalEvent.Source: PointerPath.Drawing] = [:]
        var parked: Deferred<Void, Never>?
        var armed: Duration?
        var reportsUnmatched = false

        // --- [DELIVERY]

        mutating func next(at time: Duration, parking signal: Deferred<Void, Never>) -> Step {
            switch queue.popFirst() ?? due(at: time) {
            case let outcome?: return .ready(outcome)
            case nil:
                (parked, armed) = (signal, pipeline.nextDeadline)
                return armed.map(Step.timed) ?? .idle
            }
        }

        mutating func notified() -> Deferred<Void, Never>? {
            switch parked {
            case .some where !queue.isEmpty || armed != pipeline.nextDeadline: parked.take()
            default: nil
            }
        }

        mutating func due(at time: Duration) -> Outcome? {
            context.milliseconds = milliseconds?() ?? context.milliseconds
            return scheduled(pipeline.advance(to: time, in: &context))
        }

        private func scheduled(_ decisions: [Decision]) -> Outcome? { decisions.isEmpty ? nil : .scheduled(decisions) }

        private mutating func enqueue(_ outcome: Outcome?) {
            switch (outcome, outcome?.idleMotion, queue.last?.idleMotion) {
            case (let next?, let source?, let last?) where source == last: queue[queue.index(before: queue.endIndex)] = next
            case (let next?, _, _): queue.append(next)
            case (nil, _, _): return
            }
        }

        private mutating func report(_ event: PhysicalEvent, _ route: PhysicalEvent.Route, in current: RuleContext) -> PhysicalEvent.Route {
            enqueue(.decided(Decision(event: event, target: .focused, route: route, emissions: [], interruptsPress: false), prior: [], context: current))
            return route
        }

        // --- [CONTEXT]

        var stamped: RuleContext {
            var stamped = context
            stamped.milliseconds = milliseconds?() ?? context.milliseconds
            return stamped
        }

        func effective(_ event: PhysicalEvent, application: String?) -> RuleContext {
            var captured = context
            captured.application = application ?? context.application
            captured.device = event.device
            var located = event
            located.location = event.location ?? pointer
            return locating(located, captured)
        }

        mutating func adopt(_ ambient: RuleContext) {
            var next = ambient
            (next.buttons, next.fingers, next.variables) = (context.buttons, context.fingers, context.variables)
            context = next
        }

        private mutating func observe(_ event: PhysicalEvent, from source: PhysicalEvent.Source) {
            switch (event.trigger, event.edge) {
            case (.button(let button), .down): buttons[source] = button
            case (.button, .up), (.button, .cancel): buttons[source] = nil
            case (.gesture(.rest, let count), .down), (.gesture(.rest, let count), .change): contacts[source] = count
            case (.gesture(.rest, _), .up), (.gesture(.rest, _), .cancel): contacts[source] = nil
            default: return
            }
            context.buttons = Set(buttons.values)
            context.fingers = contacts.values.max() ?? 0
        }

        // --- [ROUTING]

        mutating func route(_ event: PhysicalEvent, application: String?) -> PhysicalEvent.Route {
            context.milliseconds = milliseconds?() ?? context.milliseconds
            pointer = event.location ?? pointer
            let traced = event.trigger == .movement && trace(event)
            switch (event.trigger, recording) {
            case (.movement, .some): return traced ? .consume : .pass
            case (.movement, nil) where !pipeline.tracksMovement:
                let unmatched = Decision(event: event, target: .focused, route: .pass, emissions: [])
                enqueue(reportsUnmatched ? .decided(unmatched, prior: [], context: effective(event, application: application)) : nil)
                return .pass
            default: return process(event, application: application)
            }
        }

        private mutating func process(_ event: PhysicalEvent, application: String?) -> PhysicalEvent.Route {
            let source = PhysicalEvent.Source(event)
            observe(event, from: source)
            let current = effective(event, application: application)
            switch recording {
            case _ where suppressed.contains(source): return release(event, from: source, in: current)
            case let active?: return record(event, from: source, in: current, for: active) ?? match(event, from: source, in: current)
            case nil: return match(event, from: source, in: current)
            }
        }

        private mutating func match(_ event: PhysicalEvent, from source: PhysicalEvent.Source, in current: RuleContext) -> PhysicalEvent.Route {
            let route = decide(event, in: current)
            let owns = drawings.keys.contains { $0.device == event.device && $0.instance == event.instance }
            switch (event.trigger, event.edge, event.location) {
            case (.button, .down, let point?) where route == .pass && pipeline.tracksStrokes && !owns: drawings[source] = PointerPath.Drawing(event, at: point, in: current)
            case (.button, .up, _), (.button, .cancel, _):
                let path = endDrawing(event, from: source).flatMap { path in
                    path.stroke(at: event.timestamp, distance: pipeline.snapshot.timing.dragDistance).map { (stroke: $0, context: path.context) }
                }
                switch path {
                case (let stroke, let drawn)? where route == .pass: _ = decide(stroke, in: drawn)
                default: return route
                }
            default: return route
            }
            return route
        }

        private mutating func decide(_ event: PhysicalEvent, in current: RuleContext) -> PhysicalEvent.Route {
            var scope = current
            scope.variables = context.variables
            let captured = scope
            let (prior, decision, following) = pipeline.process(event, in: &scope)
            context.variables = scope.variables
            let isSilent = event.trigger.isPassive && !reportsUnmatched && prior.isEmpty && following.isEmpty && decision.bindingID == nil && decision.route == .pass
            enqueue(isSilent ? nil : .decided(decision, prior: prior, context: captured))
            enqueue(scheduled(following))
            return decision.route
        }

        private mutating func release(_ event: PhysicalEvent, from source: PhysicalEvent.Source, in current: RuleContext) -> PhysicalEvent.Route {
            switch event.edge {
            case .up, .cancel:
                suppressed.remove(source)
                switch (recording, endDrawing(event, from: source)) {
                case (let active?, let path?): finish(active, with: path.stroke(at: event.timestamp, distance: pipeline.snapshot.timing.dragDistance) ?? path.start, in: path.context)
                default: return report(event, .consume, in: current)
                }
            case .down, .change, .pulse: return report(event, .consume, in: current)
            }
            return report(event, .consume, in: current)
        }

        // --- [RECORDING]

        mutating func begin(_ next: Capture) {
            let paired = suppressed
            cancel(device: nil)
            (recording, suppressed) = (next, paired)
        }

        mutating func end(_ result: Deferred<Recording, CancellationError>) {
            switch recording {
            case let active? where active.result === result:
                recording = nil
                drawings.removeAll(keepingCapacity: true)
            default: return
            }
        }

        mutating func capture(_ event: PhysicalEvent) {
            switch recording {
            case let active? where drawings.isEmpty: finish(active, with: event, in: effective(event, application: nil))
            default: return
            }
        }

        private mutating func finish(_ active: Capture, with event: PhysicalEvent, in current: RuleContext) {
            recording = nil
            drawings.removeAll(keepingCapacity: true)
            var latest = current
            (latest.buttons, latest.fingers) = (context.buttons, context.fingers)
            finished = Ending(result: active.result, outcome: .success(Recording(event: event, context: latest, winner: pipeline.binding(for: event, in: current)?.id)))
        }

        private mutating func record(_ event: PhysicalEvent, from source: PhysicalEvent.Source, in current: RuleContext, for active: Capture) -> PhysicalEvent.Route? {
            switch (event.trigger, event.edge) {
            case (.application, _), (.device, _): return .pass
            case (.wheel, .change) where !event.interruptsPress: return .pass
            case (.gesture(.rest, _), _): return report(event, .pass, in: current)
            case _ where !drawings.isEmpty || active.passes(event): return report(event, .pass, in: current)
            case (_, .down), (_, .pulse), (.wheel, .change), (.axis, .change):
                switch (event.edge, event.trigger, event.location) {
                case (.down, .button, let point?):
                    suppressed.insert(source)
                    drawings[source] = PointerPath.Drawing(event, at: point, in: current)
                case (.down, _, _):
                    suppressed.insert(source)
                    finish(active, with: event, in: current)
                default: finish(active, with: event, in: current)
                }
                return report(event, .consume, in: current)
            default: return nil
            }
        }

        // --- [DRAWING]

        private mutating func trace(_ event: PhysicalEvent) -> Bool {
            switch drawings.firstIndex(where: { $0.key.device == event.device && $0.key.instance == event.instance }) {
            case let index?:
                drawings.values[index].extend(to: event.location)
                return true
            case nil: return false
            }
        }

        private mutating func endDrawing(_ event: PhysicalEvent, from source: PhysicalEvent.Source) -> PointerPath.Drawing? {
            var path = drawings.removeValue(forKey: source)
            path?.extend(to: event.location)
            return event.edge == .up ? path : nil
        }

        // --- [INTERRUPTION]

        mutating func replace(_ program: RuleSnapshot<Action>.Program, at time: Duration) -> RuleSnapshot<Action>.Program {
            let previous = exchange(&pipeline.program, with: program)
            drawings = drawings.filter { suppressed.contains($0.key) }
            enqueue(due(at: time))
            return previous
        }

        mutating func interrupt(at time: Duration) { enqueue(scheduled(pipeline.interrupt(at: time, in: &context))) }

        mutating func cancel(device: UUID?) {
            let ended = device == nil ? recording.take() : nil
            finished = ended.map { Ending(result: $0.result, outcome: .failure(CancellationError())) } ?? finished
            suppressed = suppressed.filter { device != nil && $0.device != device }
            buttons = buttons.filter { device != nil && $0.key.device != device }
            contacts = contacts.filter { device != nil && $0.key.device != device }
            drawings = drawings.filter { device != nil && $0.key.device != device }
            context.buttons = Set(buttons.values)
            context.fingers = contacts.values.max() ?? 0
            enqueue(.interrupted(device: device, decisions: pipeline.cancel(device: device, in: &context)))
        }
    }

    private let state: Mutex<State>
    private let now: @Sendable () -> Duration
    private let sleep: @Sendable (Duration) async -> Void
    private let projection: @Sendable (Action) -> ActionProjection

    public init<Time: Clock<Duration>>(
        _ options: Options = .init(), clock: Time, epoch: Time.Instant, locating: @escaping @Sendable (PhysicalEvent, RuleContext) -> RuleContext = { _, context in context }
    ) {
        let pipeline = Pipeline(RuleSnapshot<Action>(rules: [], timing: BindingTiming()), projection: options.projection)
        state = Mutex(State(pipeline: pipeline, queue: Deque(minimumCapacity: options.capacity), locating: locating, milliseconds: options.milliseconds))
        projection = options.projection
        now = { epoch.duration(to: clock.now) }
        sleep = { deadline in _ = await Result { () async throws(any Error) in try await clock.sleep(until: epoch.advanced(by: deadline), tolerance: .zero) } }
    }

    // --- [CONFIGURATION]

    public var rules: RuleSnapshot<Action> {
        get { state.withLock { $0.pipeline.snapshot } }
        set {
            let program = RuleSnapshot<Action>.Program(newValue, projection: projection)
            let time = now()
            commit { $0.replace(program, at: time) }
        }
    }

    public var context: RuleContext {
        get { state.withLock { $0.context } }
        set { commit { $0.adopt(newValue) } }
    }

    public var reportsUnmatched: Bool {
        get { state.withLock { $0.reportsUnmatched } }
        set { state.withLock { $0.reportsUnmatched = newValue } }
    }

    public func assign(_ assignment: VariableAssignment, edge: PhysicalEvent.Edge) -> RuleContext {
        commit { state in
            state.context.milliseconds = state.milliseconds?() ?? state.context.milliseconds
            state.context.apply(assignment, edge: edge)
            return state.context
        }
    }

    public func assign(_ value: VariableValue?, to variable: String) { commit { $0.context.variables[variable] = value } }

    public func matches(_ condition: RuleCondition) -> Bool { condition.matches(state.withLock { $0.stamped }) }

    public func binding(for event: PhysicalEvent) -> TriggerBinding<Action>? {
        let (pipeline, context) = state.withLock { ($0.pipeline, $0.effective(event, application: nil)) }
        return pipeline.binding(for: event, in: context)
    }

    public func binding(for binding: TriggerBinding<Action>, observed: PhysicalEvent?) -> TriggerBinding<Action>? {
        let seen = observed.flatMap { binding.trigger.matches($0.trigger) ? $0 : nil }
        let edge: PhysicalEvent.Edge? =
            switch binding.trigger {
            case _ where !binding.enabled || binding.disposition == .run && binding.outputs.isEmpty: nil
            case .chord, .sequence: nil
            case .movement, .wheel, .anyWheel, .axis: seen?.edge
            case .application, .device, .stroke, .gesture(.tap, _): .pulse
            case .key, .keyCode, .anyKey, .anyUsage, .button, .anyButton, .control, .gesture: .down
            }
        return edge.flatMap { edge in
            self.binding(
                for: PhysicalEvent(
                    trigger: seen?.trigger ?? binding.trigger, edge: edge, timestamp: now(), device: seen?.device ?? context.device, modifiers: binding.required, delta: seen?.delta ?? .zero,
                    integerValue: binding.integerValue ?? seen?.integerValue ?? 1))
        }
    }

    // --- [ROUTING]

    @discardableResult public func route(_ event: PhysicalEvent, application: String? = nil) -> PhysicalEvent.Route { commit { $0.route(event, application: application) } }

    public func route(_ event: PhysicalEvent, intercept: (PhysicalEvent) -> Bool) -> PhysicalEvent.Route { intercept(event) ? .consume : route(event) }

    public func interrupt(at time: Duration) { commit { $0.interrupt(at: time) } }

    @discardableResult public func setPresence(of device: UUID, isConnected: Bool) -> RuleContext {
        commit { state in
            switch (state.context.present.contains(device), isConnected) {
            case (false, true): state.context.present.insert(device)
            case (true, false):
                state.context.present.remove(device)
                state.cancel(device: device)
            case (true, true), (false, false): return state.context
            }
            return state.context
        }
    }

    public func cancel(device: UUID? = nil) { commit { $0.cancel(device: device) } }

    // --- [RECORDING]

    public var stopRegion: CGRect {
        get { state.withLock { $0.recording?.stop ?? .null } }
        set { state.withLock { $0.recording?.stop = newValue } }
    }

    public func isRecording(_ event: PhysicalEvent) -> Bool { state.withLock { $0.recording != nil || $0.suppressed.contains(PhysicalEvent.Source(event)) } }

    public func record(stoppingIn area: CGRect = .null) async throws(CancellationError) -> Recording {
        let result = Deferred<Recording, CancellationError>()
        let start = now()
        commit { $0.begin(Capture(result: result, start: start, stop: area)) }
        defer { commit { $0.end(result) } }
        return try await result.value()
    }

    public func capture(_ event: PhysicalEvent) { commit { $0.capture(event) } }

    // --- [OUTCOMES]

    public var outcomes: some AsyncSequence<Outcome, Never> & Sendable { Outcomes(router: self) }

    public func drain() -> [Outcome] {
        let time = now()
        return Array(sequence(state: ()) { _ in self.state.withLock { $0.queue.popFirst() ?? $0.due(at: time) } })
    }

    private func next(isolation actor: isolated (any Actor)?) async -> Outcome? {
        let signal = Deferred<Void, Never>()
        let time = now()
        switch state.withLock({ $0.next(at: time, parking: signal) }) {
        case .ready(let outcome): return outcome
        case .idle where Task.isCancelled, .timed where Task.isCancelled: return nil
        case .idle:
            _ = await signal.outcome()
            return await next(isolation: actor)
        case .timed(let deadline):
            await withDiscardingTaskGroup { group in
                group.addTask {
                    await self.sleep(deadline)
                    signal.resolve()
                }
                _ = await signal.outcome()
                group.cancelAll()
            }
            return await next(isolation: actor)
        }
    }

    @discardableResult private func commit<Output: Sendable>(_ change: (inout State) -> Output) -> Output {
        let (output, signal, ending) = state.withLock { current in
            let output = change(&current)
            return (output, current.notified(), current.finished.take())
        }
        ending?.publish()
        signal?.resolve()
        return output
    }
}

extension InputRouter.Decision {
    public enum Delivery: Sendable {
        case resolve
        case replay
        case gesture(bound: Bool)
        case interrupt
        case observe
    }

    public func delivery(physical: Bool) -> [Delivery] {
        let routing: [Delivery] =
            switch (event.trigger, route, event.edge) {
            case (.key, _, _): [.resolve]
            case (_, .replay, _): [.replay]
            case (.gesture, _, .down), (.gesture, _, .pulse), (.gesture, _, .change): [.gesture(bound: route != .pass)]
            case (_, .pass, _), (_, .consume, _), (_, .deferInput, _): []
            }
        return routing + (physical && interruptsPress ? [.interrupt] : []) + (physical || route == .replay ? [.observe] : [])
    }
}

extension Duration { public static var inputTime: Self { SuspendingClock().systemEpoch.duration(to: .now) } }
