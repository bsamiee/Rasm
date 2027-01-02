internal import Algorithms
internal import CoreGraphics
internal import CoreHID
internal import Foundation
internal import Keyboard
internal import Pointer

// --- [TYPES] ---------------------------------------------------------------------------

extension KeyboardRemapper {
    struct State: Sendable {
        enum Effect: Sendable {
            case keys([KeyboardReport.Change])
            case pause(Duration)
            case pointer(VirtualPointer.Report)
            case performed(InputRouter<Output>.Decision)
            case reply(Reply)
            case light(Bool)
        }

        private enum Contributor: Hashable, Sendable {
            case physical(PhysicalEvent.Source)
            case forwarded(PhysicalEvent.Source)
            case binding(UUID, UUID?)
            case sticky(HIDUsage, UUID?)
            case client(UUID)

            var device: UUID? {
                switch self {
                case .physical(let press), .forwarded(let press): press.device
                case .binding(_, let device), .sticky(_, let device): device
                case .client: nil
                }
            }

            var isAmbient: Bool {
                switch self {
                case .sticky, .client, .forwarded: true
                case .physical, .binding: false
                }
            }
        }

        private struct Pending: Sendable {
            let decision: InputRouter<Output>.Decision
            let deadline: Duration

            func includes(_ time: Duration) -> Bool { decision.start.timestamp <= time && time <= decision.event.timestamp }
            func isReady(through watermark: Duration, at now: Duration) -> Bool { decision.event.timestamp <= watermark || deadline <= now }
        }

        private struct Routed: Sendable {
            var deadline: Duration?
            var decision: PhysicalEvent.Route?
            var isReleased = false
        }

        private struct Scroll: Sendable {
            struct ID: Hashable, Sendable {
                let device: UUID?
                let output: UUID
            }

            var counter: MotionScroll.Counter
            var decision: InputRouter<Output>.Decision
        }

        private struct Postponed: Sendable {
            let due: Duration
            let emission: InputRouter<Output>.Emission
            let decision: InputRouter<Output>.Decision
            let owner: Contributor
        }

        private var pipeline: Pipeline<Output>
        private var pointer = MouseKey.Motion()
        private var held = HeldKeys<Contributor>()
        private var instances: [KeyboardReport.Press: (source: PhysicalEvent.Source, reference: UInt64, isForwarded: Bool)] = [:]
        private var nextInstance = UInt64.random(in: .min ... .max)
        private var routed: [PhysicalEvent.Source: Routed] = [:]
        private var deferred: [Pending] = []
        private var postponed: [Postponed] = []
        private var scrolls: [Scroll.ID: Scroll] = [:]
        private var sticks: [UUID: StickMotion.Motion] = [:]
        private var watermark = Duration.zero
        private var sessionStart = Duration.zero
        private var writes: [String: Duration] = [:]
        private var light: (isLocked: Bool, forced: Bool?) = (false, nil)
        private(set) var showsLight = false
        private var latched: Set<Modifier> = []
        private(set) var plan: Plan
        private var devices: [UUID: Device]
        private var identities: [UUID: RuleContext.Device]
        private(set) var context: RuleContext
        private(set) var recording: UUID?

        init(_ plan: Plan, context: RuleContext, recording: UUID?) {
            pipeline = Pipeline(plan.rules, projection: \.projection)
            (devices, identities) = (plan.settings, plan.identities)
            (self.plan, self.context, self.recording) = (plan, context, plan.session == .attended ? recording : nil)
            self.context.devices.merge(identities) { _, selected in selected }
        }

        var isIdle: Bool { pipeline.isIdle && held.isEmpty && routed.isEmpty && instances.isEmpty && postponed.isEmpty }

        var deadline: Duration? {
            let timers = [pipeline.nextDeadline, held.deadline, pointer.deadline].compactMap(\.self)
            let waiting = chain(deferred.lazy.map(\.deadline), postponed.lazy.map(\.due))
            let moving = chain(scrolls.values.lazy.compactMap(\.counter.deadline), sticks.values.lazy.compactMap(\.deadline))
            return chain(chain(timers, waiting), chain(moving, routed.values.lazy.compactMap(\.deadline))).min()
        }

        private var tuning: MouseKey.Motion.Tuning { .init(interval: plan.options.pointerInterval, scale: plan.options.mouseKeyScale, invertsWheel: !context.preferences.scrollsNaturally) }

        private var ambient: CGEventFlags { held.flags(where: \.isAmbient).union(light.isLocked ? .maskAlphaShift : []) }

        // --- [REQUESTS]

        mutating func receive(_ request: Request, at now: Duration) -> [Effect] {
            switch request {
            case .configure(let next, let context, let time, let capture): return configure(next, context: context, recording: capture, at: time) + advance(to: now)
            case .context(let next, let time): return update(next, at: time) + advance(to: now)
            case .progress(let through, let cancellation):
                watermark = max(watermark, through)
                return cancellation.map { interrupt(at: $0, through: now) } ?? advance(to: now)
            case .resolve(let press, let edge, let route): return resolve(press, edge: edge, route: route)
            case .perform(let emission, let event):
                let decision = InputRouter<Output>.Decision(event: event, target: .focused, route: .consume, emissions: [emission])
                return emit(emission, of: decision, from: .client(emission.press), at: now) + publishLatched()
            case .record(let capture):
                recording = plan.session == .attended ? capture : nil
                return advance(to: now)
            case .pause, .disable, .activate, .publish: return advance(to: now)
            }
        }

        private mutating func configure(_ next: Plan, context: RuleContext, recording capture: UUID?, at time: Duration) -> [Effect] {
            let wasAttended = plan.session == .attended
            pipeline = next.rules == plan.rules ? pipeline : pipeline.replacing(next.rules)
            (plan, devices, identities) = (next, next.settings, next.identities)
            recording = next.session == .attended ? capture : nil
            sticks = Dictionary(uniqueKeysWithValues: sticks.compactMap { id, motion in devices[id].map { (id, motion.applying($0.options.sticks)) } })
            sessionStart = !wasAttended && next.session == .attended ? time : sessionStart
            let released = wasAttended && next.session != .attended ? endForwarding() : []
            return update(context, at: time) + released + showLight(next.overridesLight ? light.forced : nil)
        }

        private mutating func update(_ next: RuleContext, at time: Duration) -> [Effect] {
            let (previous, wasSuspended) = (context, context.suspendsDevices)
            writes = writes.filter { $0.value > time }
            context = next
            context.milliseconds = previous.milliseconds
            context.devices.merge(identities) { _, selected in selected }
            writes.keys.forEach { context.variables[$0] = previous.variables[$0] }
            return wasSuspended == context.suspendsDevices ? [] : releaseAll(at: time)
        }

        mutating func tick(milliseconds: Int64, present: Set<UUID>?) { (context.milliseconds, context.present) = (milliseconds, present ?? context.present) }

        private mutating func write(_ variables: [String: VariableValue], at now: Duration) -> [Effect] {
            let previous = exchange(&context.variables, with: variables)
            let changed = previous == variables ? [] : Set(previous.keys).union(variables.keys).filter { previous[$0] != variables[$0] }.sorted()
            changed.forEach { writes[$0] = now }
            return changed.map { .reply(.variable($0, variables[$0], at: now)) }
        }

        // --- [PIPELINE]

        private func scope(of device: UUID?) -> RuleContext {
            var current = context
            (current.device, current.profile, current.keyboardType) = (device, device.flatMap { devices[$0]?.profile }, plan.options.standardType)
            return current
        }

        private mutating func run(on device: UUID? = nil, at now: Duration, _ step: (inout Pipeline<Output>, inout RuleContext) -> [InputRouter<Output>.Decision]) -> [Effect] {
            var current = scope(of: device)
            let decisions = step(&pipeline, &current)
            return write(current.variables, at: now) + decisions.flatMap { apply($0, at: now) } + publishLatched()
        }

        mutating func interrupt(at time: Duration, through now: Duration) -> [Effect] {
            let cancelled = deferred.filter { $0.includes(time) }
            deferred.removeAll { $0.includes(time) }
            let settled: [Effect] = cancelled.map { .performed($0.decision.selecting([], isTerminal: true)) }
            return settled + run(at: now) { $0.interrupt(at: time, in: &$1) } + advance(to: now)
        }

        mutating func route(_ event: PhysicalEvent, isForwarded: Bool) -> [Effect] {
            switch event.device {
            case .some where context.suspendsDevices:
                return apply(InputRouter<Output>.Decision(event: event, target: .focused, route: .pass, emissions: [], interruptsPress: false), at: event.timestamp)
            case let device? where !isForwarded:
                return run(on: device, at: event.timestamp) { pipeline, current in
                    let (prior, decision, following) = pipeline.process(event, in: &current)
                    return prior + [decision] + following
                }
            case .some, nil: return forward(event, for: PhysicalEvent.Source(event))
            }
        }

        // --- [INPUT]

        mutating func input(_ press: KeyboardReport.Press, change: KeyboardReport.Change, from device: UUID, on reference: UInt64, at time: Duration) -> [Effect] {
            let pending = settle(at: time)
            let flags = ambient
            switch (change, instances[press]) {
            case (.pressed(let key), nil):
                nextInstance &+= 1
                let event = PhysicalEvent(trigger: Trigger(key), edge: .down, timestamp: time, device: device, modifiers: flags, instance: nextInstance, integerValue: press.integerValue)
                switch recording.take() {
                case let capture?: return pending + [.reply(.recorded(capture, event))]
                case nil:
                    let keys: [Trigger?] = [event.trigger, .anyKey, event.trigger.pageWildcard]
                    let isForwarded = forwards(event) && !plan.forwarded.isDisjoint(with: keys.compacted())
                    instances[press] = (PhysicalEvent.Source(event), reference, isForwarded)
                    return pending + route(event, isForwarded: isForwarded)
                }
            case (.pressed, let known?): return pending + route(known.source.event(.down, at: time, flags: flags, integerValue: press.integerValue), isForwarded: known.isForwarded)
            case (.released, let known?):
                instances[press] = nil
                return pending + route(known.source.event(.up, at: time, flags: flags, integerValue: press.integerValue), isForwarded: known.isForwarded)
            case (.released, nil): return pending
            }
        }

        mutating func pointing(_ event: PhysicalEvent) -> [Effect] {
            let moved = event.device.flatMap { devices[$0] }.map { $0.options.motion(event) } ?? event
            switch (moved, event.device, recording) {
            case (nil, _, _): return []
            case (let input?, nil, _): return input.interruptsPress ? interrupt(at: input.timestamp, through: input.timestamp) : []
            case (let input?, _, let capture?) where input.interruptsPress:
                recording = nil
                return [.reply(.recorded(capture, input.carrying(ambient)))]
            case (let input?, _, _): return route(input.carrying(ambient), isForwarded: false)
            }
        }

        mutating func stick(_ value: Double, of device: UUID, role: StickMotion.Role, component: Int, at time: Duration) -> [Effect] {
            var motion = sticks[device] ?? StickMotion.Motion(devices[device]?.options.sticks ?? .init())
            let moved = motion.receive(value, from: role, at: component, time: time, in: scope(of: device))
            sticks[device] = motion
            return travel(moved, of: device, at: time)
        }

        private mutating func travel(_ moved: (trigger: Trigger, delta: SIMD2<Double>)?, of device: UUID, at time: Duration) -> [Effect] {
            moved.map { pointing(PhysicalEvent(trigger: $0.trigger, edge: .change, timestamp: time, device: device, delta: $0.delta)) } ?? []
        }

        private func reports(_ start: PhysicalEvent) -> Bool { plan.session != .unattended && start.timestamp >= sessionStart }
        private func forwards(_ start: PhysicalEvent) -> Bool { plan.session == .attended && start.timestamp >= sessionStart }

        // --- [FORWARDED_INPUT]

        private mutating func forward(_ event: PhysicalEvent, for press: PhysicalEvent.Source) -> [Effect] {
            let deadline = event.timestamp + plan.options.acquisitionTimeout
            switch (event.edge, routed[press]) {
            case (.down, nil): routed[press] = Routed(deadline: deadline)
            case (.cancel, _):
                routed[press] = nil
                return [.reply(.route(event))] + replace(.forwarded(press), with: [])
            case (.up, nil): return replace(.forwarded(press), with: [])
            case (.up, .some):
                routed[press]?.isReleased = true
                routed[press]?.deadline = deadline
            default: return [.reply(.route(event))]
            }
            return [.reply(.route(event))]
        }

        private mutating func resolve(_ press: PhysicalEvent.Source, edge: PhysicalEvent.Edge, route: PhysicalEvent.Route) -> [Effect] {
            switch (edge, routed[press]) {
            case (.down, var state?):
                state.decision = route
                state.deadline = state.isReleased ? state.deadline : nil
                routed[press] = state
            case (.up, let state?) where state.isReleased && route != .deferInput: routed.removeValue(forKey: press)
            case (.cancel, .some): routed.removeValue(forKey: press)
            default: return []
            }
            return deliver(press, to: .forwarded(press), edge: edge, route: route)
        }

        private mutating func deliver(_ press: PhysicalEvent.Source, to owner: Contributor, edge: PhysicalEvent.Edge, route: PhysicalEvent.Route) -> [Effect] {
            switch (edge, route, press.trigger.usage) {
            case (.down, .pass, let usage?), (.down, .replay, let usage?): return replace(owner, with: [usage])
            case (.up, .replay, let usage?): return replace(owner, with: [usage]) + replace(owner, with: [])
            case (.up, _, _), (.cancel, _, _): return replace(owner, with: [])
            default: return []
            }
        }

        // --- [TIMING]

        mutating func advance(to now: Duration) -> [Effect] {
            let pending = settle(at: now)
            let motion = pointer.advance(at: now, tuning: tuning).map(Effect.pointer)
            return pending + motion + scroll(at: now) + steer(at: now) + run(at: now) { $0.advance(to: now, in: &$1) }
        }

        private mutating func settle(at now: Duration) -> [Effect] {
            let expired = keys(held.expire(at: now))
            let unanswered = routed.filter { $0.value.deadline.map { $0 <= now } == true }
            let replayed = unanswered.flatMap { press, state -> [Effect] in
                routed.removeValue(forKey: press)
                let route: PhysicalEvent.Route = state.decision == .consume ? .consume : .replay
                return [press.cancel(at: now)] + deliver(press, to: .forwarded(press), edge: state.isReleased ? .up : .down, route: route)
            }
            let (through, queue, timed) = (watermark, deferred, postponed)
            deferred.removeAll { $0.isReady(through: through, at: now) }
            postponed.removeAll { $0.due <= now }
            let late = timed.filter { $0.due <= now }.sorted(using: KeyPathComparator(\.due)).flatMap { emit($0.emission, of: $0.decision, from: $0.owner, at: now) }
            return expired + replayed + late + queue.filter { $0.isReady(through: through, at: now) }.flatMap { perform($0.decision, at: now) }
        }

        private mutating func scroll(at now: Duration) -> [Effect] {
            let due: [Scroll.ID] = scrolls.filter { _, scroll in scroll.counter.deadline.map { $0 <= now } == true }.map(\.key)
            return due.flatMap { id -> [Effect] in
                let decision: InputRouter<Output>.Decision? = scrolls[id]?.decision
                let bound: UUID? = decision.flatMap { held in pipeline.binding(for: held.event.carrying(ambient), in: scope(of: id.device))?.id }
                let holds: Bool = decision != nil && bound == decision?.bindingID
                let wheel: SIMD2<Double> = scrolls[id]?.counter.advance(at: now, interval: plan.options.pointerInterval) ?? .zero
                scrolls[id] = holds ? scrolls[id] : nil
                return holds ? post(pointer.scroll(wheel), suppressing: decision?.mandatory ?? [], from: .binding(id.output, id.device)) : []
            }
        }

        private mutating func steer(at now: Duration) -> [Effect] {
            Array(sticks.keys).flatMap { device in
                let reach = scope(of: device)
                let moved = sticks[device]?.advance(at: now, in: reach)
                return travel(moved, of: device, at: now)
            }
        }

        // --- [ENDING]

        mutating func finish(at time: Duration) -> [Effect] {
            let cancelled: [Effect] = run(at: time) { pipeline, context in pipeline.cancel(in: &context).filter { decision in decision.event.edge == .cancel } }
            let pending: [Effect] = routed.keys.map { press in press.cancel(at: time) }
            let lifted: [Effect] = pointer.detach(nil).map(Effect.pointer)
            return pending + cancelled + lifted + [.keys(held.releaseAll())]
        }

        private mutating func releaseAll(at time: Duration) -> [Effect] {
            let released = finish(at: time)
            (routed, instances, deferred, postponed, scrolls, sticks) = ([:], [:], [], [], [:], [:])
            return released
        }

        mutating func detach(reference: UInt64, at time: Duration) -> [Effect] {
            let detached = instances.filter { $0.value.reference == reference }
            return detached.flatMap { key, known -> [Effect] in
                instances[key] = nil
                return route(known.source.event(.cancel, at: time, integerValue: key.integerValue), isForwarded: known.isForwarded)
            }
        }

        mutating func cancel(device: UUID, at time: Duration) -> [Effect] {
            let pending = routed.keys.filter { $0.device == device }
            routed = routed.filter { $0.key.device != device }
            deferred.removeAll { $0.decision.start.device == device }
            instances = instances.filter { $0.value.source.device != device }
            scrolls = scrolls.filter { $0.key.device != device }
            sticks[device] = nil
            let releases = postponed.filter { $0.decision.start.device == device && $0.emission.edge == .up }
            postponed.removeAll { $0.decision.start.device == device }
            let ended = releases.flatMap { emit($0.emission, of: $0.decision, from: $0.owner, at: time) }
            let buttons = ended + pointer.detach(device).map(Effect.pointer)
            let released = keys(held.release { $0.device == device })
            return buttons + pending.map { $0.cancel(at: time) } + released + run(on: device, at: time) { $0.cancel(device: device, in: &$1) }
        }

        private mutating func endForwarding() -> [Effect] {
            recording = nil
            routed.removeAll(keepingCapacity: true)
            instances = instances.filter { !$0.value.isForwarded }
            deferred.removeAll(keepingCapacity: true)
            return keys(
                held.release { owner in
                    switch owner {
                    case .forwarded: true
                    case .physical, .binding, .sticky, .client: false
                    }
                })
        }

        // --- [OUTPUT]

        private mutating func apply(_ decision: InputRouter<Output>.Decision, at now: Duration) -> [Effect] {
            let event = decision.event
            let isForwarding = forwards(decision.start)
            let interruption: [Effect] = isForwarding && decision.interruptsPress ? [.reply(.interrupt(at: event.timestamp))] : []
            let immediate = deliver(decision) + interruption
            switch event.edge {
            case .up where isForwarding && plan.options.cancelWindow > .zero && event.timestamp > watermark && decision.emissions.contains(where: { $0.output.phase == .alone }):
                let (due, waiting) = decision.emissions.partitioned { $0.output.phase == .alone }
                let isRequested = deferred.last?.decision.event.timestamp == event.timestamp
                deferred.append(Pending(decision: decision.selecting(waiting), deadline: event.timestamp + plan.options.cancelWindow))
                return immediate + perform(decision.selecting(due, isTerminal: false), at: now) + (isRequested ? [] : [.reply(.progress(through: event.timestamp))])
            default: return immediate + perform(decision, at: now)
            }
        }

        private mutating func deliver(_ decision: InputRouter<Output>.Decision) -> [Effect] {
            let (event, passes) = (decision.event, decision.route == .pass || decision.route == .replay)
            let owner = Contributor.physical(PhysicalEvent.Source(event))
            switch (event.trigger.isPointing, event.edge) {
            case (true, .down) where passes: return keys(held.strike(for: owner)) + pointer.deliver(event, route: decision.route).map(Effect.pointer)
            case (true, .up), (true, .cancel): return pointer.deliver(event, route: decision.route).map(Effect.pointer) + replace(owner, with: [])
            case (true, _): return pointer.deliver(event, route: decision.route).map(Effect.pointer)
            case (false, _): return deliver(PhysicalEvent.Source(event), to: owner, edge: event.edge, route: decision.route)
            }
        }

        private mutating func perform(_ decision: InputRouter<Output>.Decision, at now: Duration) -> [Effect] {
            let starts = decision.emissions.reductions(now) { time, emission in time + (emission.edge == .pulse ? emission.output.hold : .zero) }
            let effects = zip(decision.emissions, starts).flatMap { emission, start -> [Effect] in
                let owner = Contributor.binding(emission.press, decision.start.device)
                let isRelease = emission.edge == .up || emission.edge == .cancel
                let due = isRelease ? postponed.last { $0.emission.press == emission.press }?.due ?? now : start
                postponed.append(contentsOf: due > now ? [Postponed(due: due, emission: emission, decision: decision, owner: owner)] : [])
                return due > now ? [] : emit(emission, of: decision, from: owner, at: now)
            }
            return decision.bindingID != nil && reports(decision.start) ? effects + [.performed(decision)] : effects
        }

        private mutating func emit(_ emission: InputRouter<Output>.Emission, of decision: InputRouter<Output>.Decision, from owner: Contributor, at now: Duration) -> [Effect] {
            let isRelease = emission.edge == .up || emission.edge == .cancel
            switch (emission.output.action, emission.trigger) {
            case (.key, _), (.modifiers, _): return press(emission.output.action.usages, emission, of: decision, from: owner, at: now)
            case (.input, .button(let button)?): return move(.init(buttons: [button]), emission, of: decision, from: owner, at: now)
            case (.input, let trigger?): return press([trigger.usage].compactMap(\.self), emission, of: decision, from: owner, at: now)
            case (.pointer(let key), _): return move(key, emission, of: decision, from: owner, at: now)
            case (.light(let state), _) where !isRelease: return showLight(state)
            case (.stickyKeys(let keys, let change), _) where !isRelease: return self.keys(held.latch(keys.compactMap(\.usage), change) { .sticky($0, decision.start.device) })
            case (.motion(let transform), _) where !isRelease: return transform(decision.event).map { post(pointer.move($0), suppressing: decision.mandatory, from: owner) } ?? []
            case (.scroll(let options), _) where !isRelease:
                let id = Scroll.ID(device: decision.event.device, output: emission.output.id)
                var counter = scrolls[id]?.counter ?? MotionScroll.Counter(options)
                let wheel = counter.receive(decision.event.delta, at: decision.event.timestamp, interval: plan.options.pointerInterval)
                scrolls[id] = Scroll(counter: counter, decision: decision)
                return post(pointer.scroll(wheel), suppressing: decision.mandatory, from: owner)
            case (.deferred, _) where emission.edge == .down: return keys(held.suppress(decision.mandatory, for: owner))
            case (.deferred, _) where isRelease: return replace(owner, with: [])
            case (.input, nil), (.light, _), (.stickyKeys, _), (.motion, _), (.scroll, _), (.deferred, _), (.variable, _): return []
            }
        }

        private func modifiers(of emission: InputRouter<Output>.Emission, suppressing mandatory: CGEventFlags) -> (held: CGEventFlags, suppressed: CGEventFlags) {
            let flags = emission.output.flags.union(emission.accompanying)
            return emission.modifiers.map { (flags.union($0), mandatory.union(held.flags.removing($0))) } ?? (flags, mandatory)
        }

        private mutating func press(_ usages: [HIDUsage], _ emission: InputRouter<Output>.Emission, of decision: InputRouter<Output>.Decision, from owner: Contributor, at now: Duration) -> [Effect] {
            let hold = emission.output.hold
            let (flags, suppressed) = modifiers(of: emission, suppressing: decision.mandatory)
            let standing: CGEventFlags = usages.contains(where: \.isFunctionKey) ? flags.intersection(.maskSecondaryFn) : []
            switch emission.edge {
            case .up where held.expires(owner): return []
            case .up, .cancel: return replace(owner, with: [])
            case .down, .pulse, .change:
                let pressed = held.replace(standing.usages + usages, for: owner, accompaniedBy: flags.subtracting(standing).usages, until: hold > .zero ? now + hold : nil, suppressing: suppressed)
                return keys(pressed) + (emission.edge != .down && hold <= .zero ? replace(owner, with: []) : [])
            }
        }

        private mutating func move(_ key: MouseKey, _ emission: InputRouter<Output>.Emission, of decision: InputRouter<Output>.Decision, from owner: Contributor, at now: Duration) -> [Effect] {
            let hold = emission.output.hold
            let (flags, suppressed) = modifiers(of: emission, suppressing: decision.mandatory)
            func turn(_ edge: PhysicalEvent.Edge) -> [Effect] { pointer.apply(key, from: decision.start.device, press: emission.press, edge: edge, at: now, tuning: tuning).map(Effect.pointer) }
            switch emission.edge {
            case .up where postponed.contains { $0.emission.press == emission.press }: return []
            case .up, .cancel: return turn(emission.edge) + replace(owner, with: [])
            case .down, .pulse, .change:
                let struck = keys(held.strike(for: owner, accompaniedBy: flags.usages, suppressing: suppressed))
                postponed.append(contentsOf: hold > .zero ? [Postponed(due: now + hold, emission: emission.ending(with: .up), decision: decision, owner: owner)] : [])
                let isTap = emission.edge != .down && hold <= .zero
                return struck + turn(isTap ? .pulse : .down) + (isTap ? replace(owner, with: []) : [])
            }
        }

        private mutating func post(_ reports: [VirtualPointer.Report], suppressing flags: CGEventFlags, from owner: Contributor) -> [Effect] {
            reports.isEmpty ? [] : keys(held.suppress(flags, for: owner)) + reports.map(Effect.pointer) + replace(owner, with: [])
        }

        private mutating func replace(_ owner: Contributor, with usages: [HIDUsage]) -> [Effect] { keys(held.replace(usages, for: owner)) }

        private func keys(_ changes: [KeyboardReport.Change]) -> [Effect] {
            let sleeps = changes.contains { change in
                switch change {
                case .pressed(let usage): startsSleep(usage)
                case .released: false
                }
            }
            return changes.isEmpty ? [] : (sleeps ? [.pause(plan.options.sleepDelay)] : []) + [.keys(changes)]
        }

        private func startsSleep(_ usage: HIDUsage) -> Bool {
            switch usage {
            case .keyboardOrKeypad(.keyboardPower), .consumer(.power), .consumer(.eject): held.flags.isSuperset(of: [.maskCommand, .maskAlternate])
            case .keyboardOrKeypad(.keyboardEscape): plan.session == .unattended
            default: false
            }
        }

        // --- [STATUS]

        mutating func setCapsLock(_ isLocked: Bool) -> [Effect] {
            light.isLocked = isLocked
            return showLight(light.forced)
        }

        private mutating func showLight(_ state: Bool?) -> [Effect] {
            light.forced = state
            let shown = state ?? light.isLocked
            return exchange(&showsLight, with: shown) == shown ? [] : [.light(shown)]
        }

        private mutating func publishLatched() -> [Effect] {
            let current = held.stickyFlags.modifiers
            return exchange(&latched, with: current) == current ? [] : [.reply(.sticky(current))]
        }
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension PhysicalEvent {
    fileprivate func carrying(_ flags: CGEventFlags) -> Self {
        var event = self
        event.modifiers = flags
        return event
    }
}

extension PhysicalEvent.Source {
    fileprivate func event(_ edge: PhysicalEvent.Edge, at time: Duration, flags: CGEventFlags = [], integerValue: Int = 1) -> PhysicalEvent {
        PhysicalEvent(trigger: trigger, edge: edge, timestamp: time, device: device, modifiers: flags, instance: instance, integerValue: integerValue)
    }

    fileprivate func cancel(at time: Duration) -> KeyboardRemapper.State.Effect { .reply(.route(event(.cancel, at: time))) }
}
