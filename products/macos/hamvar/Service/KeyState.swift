internal import CoreGraphics
internal import CoreHID
internal import Foundation
internal import HamvarKeyboardProtocol
internal import InputMapping
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

struct KeyState: Sendable {
    enum Effect: Sendable {
        case keys([KeyboardReport.Change])
        case performed(InputDecision<KeyboardOutput>)
        case reply(KeyboardReply)
        case light(Bool)
        case late
    }

    private enum Contributor: Hashable, Sendable {
        case physical(InputSource)
        case binding(UUID, UUID?)
        case sticky(UUID, UUID?)
        case client(UUID)

        var device: UUID? {
            switch self {
            case .physical(let press): press.device
            case .binding(_, let device), .sticky(_, let device): device
            case .client: nil
            }
        }
    }

    private struct Pending: Sendable {
        let decision: InputDecision<KeyboardOutput>
        let deadline: Duration

        func includes(_ time: Duration) -> Bool { decision.opening.timestamp <= time && time <= decision.event.timestamp }
        func ready(through watermark: Duration, at now: Duration) -> Bool { decision.event.timestamp <= watermark || deadline <= now }
    }

    private struct Routed: Sendable {
        var deadline: Duration?
        var decision: InputRouteDecision?
        var released = false
    }

    private var matcher: Matcher<KeyboardOutput>
    private var held = HeldKeys<Contributor>()
    private var instances: [KeyboardReport.Press: (source: InputSource, reference: UInt64, forwarded: Bool)] = [:]
    private var nextInstance = UInt64.random(in: .min ... .max)
    private var routed: [InputSource: Routed] = [:]
    private var modifiers: Set<HIDUsage> = []
    private var sticky: [UUID: Contributor] = [:]
    private var latched: [Contributor: [Contributor]] = [:]
    private var releases: [Contributor: Duration] = [:]
    private var deferred: [Pending] = []
    private var watermark = Duration.zero
    private var sessionStart = Duration.zero
    private var writes: [String: Duration] = [:]
    private(set) var plan: KeyboardPlan
    private var profiles: [UUID: UUID]
    private(set) var context: InputContext
    private(set) var recording: UUID?

    init(_ plan: KeyboardPlan, context: InputContext, recording: UUID?) {
        matcher = Matcher(snapshot: plan.snapshot, substitution: \.trigger)
        profiles = plan.profiles
        (self.plan, self.context, self.recording) = (plan, context, plan.allowsSessionInput ? recording : nil)
    }

    var deadline: Duration? {
        let alone = deferred.lazy.map(\.deadline).min()
        let replies = routed.values.lazy.compactMap(\.deadline).min()
        let timers: [Duration?] = [matcher.nextDeadline, releases.values.min(), alone, replies]
        return timers.lazy.compactMap(\.self).min()
    }

    // --- [INPUT]

    mutating func receive(_ request: KeyboardRequest, at now: Duration) -> [Effect] {
        switch request {
        case .configure(let next, let context, let time, _):
            let wasInteractive = plan.allowsSessionInput
            switch next.snapshot {
            case plan.snapshot: break
            default: matcher.snapshot = next.snapshot
            }
            (plan, profiles) = (next, next.profiles)
            update(context, at: time)
            sessionStart = !wasInteractive && next.allowsSessionInput ? time : sessionStart
            let released = wasInteractive && !next.allowsSessionInput ? endSessionInput() : []
            return released + advance(to: now)
        case .context(let next, let time): update(next, at: time)
        case .progress(let through, let cancellation):
            watermark = max(watermark, through)
            switch cancellation {
            case let time?: return interrupt(at: time, through: now)
            case nil: break
            }
        case .resolve(let press, let edge, let route): return resolve(press, edge: edge, route: route)
        case .hold(let keys, let press): return replace(.client(press), with: plan.allowsSessionInput ? keys.compactMap(\.usage) : [])
        case .light(let enabled): return [.light(enabled)]
        case .record(let capture): recording = plan.allowsSessionInput ? capture : nil
        case .pause, .disable, .activate: break
        }
        return advance(to: now)
    }

    private mutating func update(_ next: InputContext, at time: Duration) {
        writes = writes.filter { $0.value > time }
        let pending = context.variables.filter { writes[$0.key] != nil }
        context = next
        context.variables.merge(pending) { _, local in local }
    }

    mutating func interrupt(at time: Duration, through now: Duration) -> [Effect] {
        matcher.interrupt(at: time)
        let cancelled = deferred.filter { $0.includes(time) }
        deferred.removeAll { $0.includes(time) }
        let settled: [Effect] = cancelled.map { .performed($0.decision.selecting([], terminal: true)) }
        return settled + advance(to: now)
    }

    mutating func input(_ press: KeyboardReport.Press, change: KeyboardReport.Change, from device: UUID, on reference: UInt64, at time: Duration) -> [Effect] {
        let pending = releases.isEmpty && routed.isEmpty && deferred.isEmpty ? [] : settle(at: time)
        let flags = CGEventFlags(modifiers.compactMap(Modifier.flags(for:)))
        switch (change, instances[press]) {
        case (.pressed(let key), nil):
            nextInstance &+= 1
            let event = NormalizedInput(trigger: InputTrigger(key), edge: .down, timestamp: time, device: device, modifiers: flags, instance: nextInstance)
            switch recording.take() {
            case let capture?: return pending + [.reply(.recorded(capture, event))]
            case nil:
                let forwarded = admits(event) && (plan.forwarded.contains(event.trigger) || plan.forwarded.contains(.anyKey))
                instances[press] = (InputSource(event), reference, forwarded)
                return pending + route(event, forwarded: forwarded)
            }
        case (.pressed, let held?): return pending + route(held.source.event(.down, at: time, flags: flags), forwarded: held.forwarded)
        case (.released, let held?):
            instances[press] = nil
            return pending + route(held.source.event(.up, at: time, flags: flags), forwarded: held.forwarded)
        case (.released, nil): return pending
        }
    }

    private func admits(_ opening: NormalizedInput) -> Bool { plan.allowsSessionInput && opening.timestamp >= sessionStart }

    private mutating func route(_ event: NormalizedInput, forwarded: Bool) -> [Effect] {
        switch event.device {
        case let device? where !forwarded:
            var current = context
            (current.device, current.profile) = (device, profiles[device])
            let result = matcher.process(event, in: current)
            let prior = result.prior.flatMap { apply($0, at: event.timestamp) }
            return prior + apply(result.decision, at: event.timestamp)
        default: return forward(event, for: InputSource(event))
        }
    }

    // --- [MIXED INPUT]

    private mutating func forward(_ event: NormalizedInput, for press: InputSource) -> [Effect] {
        let deadline = event.timestamp + plan.acquisitionTimeout
        switch (event.edge, routed[press]) {
        case (.down, nil): routed[press] = Routed(deadline: deadline)
        case (.cancel, _):
            routed[press] = nil
            return [.reply(.route(event))] + replace(.physical(press), with: [])
        case (.up, nil): return replace(.physical(press), with: [])
        case (.up, .some):
            routed[press]?.released = true
            routed[press]?.deadline = deadline
        default: break
        }
        return [.reply(.route(event))]
    }

    private mutating func resolve(_ press: InputSource, edge: InputEdge, route: InputRouteDecision) -> [Effect] {
        switch (edge, routed[press]) {
        case (.down, var state?):
            state.decision = route
            state.deadline = state.released ? state.deadline : nil
            routed[press] = state
        case (.up, let state?) where state.released && route != .deferInput: routed.removeValue(forKey: press)
        case (.cancel, .some): routed.removeValue(forKey: press)
        default: return []
        }
        return deliver(press, edge: edge, route: route)
    }

    private mutating func deliver(_ press: InputSource, edge: InputEdge, route: InputRouteDecision) -> [Effect] {
        let owner = Contributor.physical(press)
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
        let decisions = matcher.advance(to: now)
        return pending + decisions.flatMap { apply($0, at: now) }
    }

    private mutating func settle(at now: Duration) -> [Effect] {
        let due = releases.lazy.filter { $0.value <= now }.sorted(using: KeyPathComparator(\.value))
        var effects = due.flatMap { owner, _ in replace(owner, with: []) }
        let expired = routed.filter { $0.value.deadline.map { $0 <= now } == true }
        effects += expired.flatMap { press, state in
            routed.removeValue(forKey: press)
            let route: InputRouteDecision = state.decision == .consume ? .consume : .replay
            return [press.cancel(at: now)] + deliver(press, edge: state.released ? .up : .down, route: route)
        }
        let through = watermark
        let queued = deferred.filter { $0.ready(through: through, at: now) }
        deferred.removeAll { $0.ready(through: through, at: now) }
        effects += queued.flatMap { item in
            let missed: [Effect] = item.decision.event.timestamp > through ? [.late] : []
            return missed + perform(item.decision, at: now)
        }
        return effects
    }

    mutating func finish(at time: Duration) -> [Effect] {
        let cancelled = matcher.cancel().filter { $0.event.edge == .cancel }
        let keys = routed.keys.map { $0.cancel(at: time) }
        let actions = cancelled.flatMap { apply($0, at: time) }
        return keys + actions + [.keys(held.releaseAll())]
    }

    mutating func detach(reference: UInt64, at time: Duration) -> [Effect] {
        let detached = instances.filter { $0.value.reference == reference }
        return detached.flatMap { key, held in
            instances[key] = nil
            return route(held.source.event(.cancel, at: time), forwarded: held.forwarded)
        }
    }

    mutating func cancel(device: UUID, at time: Duration) -> [Effect] {
        let cancelled = matcher.cancel(device: device)
        let keys = routed.keys.filter { $0.device == device }
        routed = routed.filter { $0.key.device != device }
        deferred.removeAll { $0.decision.opening.device == device }
        instances = instances.filter { $0.value.source.device != device }
        let effects = keys.map { $0.cancel(at: time) }
        return effects + withdraw { $0.device == device } + cancelled.flatMap { apply($0, at: time) }
    }

    private mutating func endSessionInput() -> [Effect] {
        recording = nil
        let mixed = Set(routed.keys)
        routed.removeAll(keepingCapacity: true)
        instances = instances.filter { !$0.value.forwarded }
        deferred.removeAll(keepingCapacity: true)
        return withdraw { owner in
            switch owner {
            case .client: true
            case .physical(let source): mixed.contains(source)
            case .binding, .sticky: false
            }
        }
    }

    private mutating func withdraw(_ matches: (Contributor) -> Bool) -> [Effect] {
        releases = releases.filter { !matches($0.key) }
        sticky = sticky.filter { !matches($0.value) }
        let consumed = Set(latched.filter { matches($0.key) }.values.joined())
        latched = latched.filter { !matches($0.key) }.compactMapValues { owners in
            let remaining = owners.filter { !matches($0) }
            return remaining.isEmpty ? nil : remaining
        }
        let released = held.release { matches($0) || consumed.contains($0) }
        return reconcile(released)
    }

    // --- [OUTPUT]

    private mutating func apply(_ decision: InputDecision<KeyboardOutput>, at now: Duration) -> [Effect] {
        let event = decision.event
        let session = admits(decision.opening)
        let physical = deliver(InputSource(event), edge: event.edge, route: decision.route)
        let interruption: [Effect] = session && decision.interruptsPress ? [.reply(.interrupt(at: event.timestamp))] : []
        let immediate = physical + interruption
        switch event.edge {
        case .up where session && plan.cancelWindow > .zero && event.timestamp > watermark && decision.emissions.contains(where: { $0.output.phase == .alone }):
            let waiting = decision.selecting(decision.emissions.filter { $0.output.phase == .alone }, terminal: decision.isTerminal)
            let nowDue = decision.selecting(decision.emissions.filter { $0.output.phase != .alone }, terminal: false)
            let requested = deferred.last?.decision.event.timestamp == event.timestamp
            deferred.append(Pending(decision: waiting, deadline: event.timestamp + plan.cancelWindow))
            let progress: [Effect] = requested ? [] : [.reply(.progress(through: event.timestamp))]
            return immediate + perform(nowDue, at: now) + progress
        default: return immediate + perform(decision, at: now)
        }
    }

    private mutating func perform(_ decision: InputDecision<KeyboardOutput>, at now: Duration) -> [Effect] {
        let visible = admits(decision.opening)
        let effects = decision.emissions.flatMap { emit($0, device: decision.opening.device, at: now, visible: visible) }
        return decision.row != nil && visible ? effects + [.performed(decision)] : effects
    }

    private mutating func emit(_ emission: InputEmission<KeyboardOutput>, device: UUID?, at now: Duration, visible: Bool) -> [Effect] {
        let output = emission.output
        let released = emission.edge == .up || emission.edge == .cancel
        switch output.action {
        case .action: return []
        case .variable(let name, let value) where !released && visible:
            context.variables[name] = value
            writes[name] = now
            return [.reply(.variable(name, value, at: now))]
        case .light(let enabled) where !released: return [.light(enabled)]
        case .sticky where !released:
            switch sticky.removeValue(forKey: output.id) {
            case let owner?: return replace(owner, with: [])
            case nil:
                let owner = Contributor.sticky(emission.press, device)
                sticky[output.id] = owner
                return replace(owner, with: output.action.usages)
            }
        case .modifiers, .key:
            let owner = Contributor.binding(emission.press, device)
            switch emission.edge {
            case .up where releases[owner] != nil: return []
            case .up, .cancel: return replace(owner, with: [])
            default: break
            }
            let usages = Modifier.allCases.filter(output.modifiers.contains).map(\.usage) + output.action.usages
            let changes = replace(owner, with: usages)
            switch emission.edge {
            case _ where output.hold > .zero: releases[owner] = now + output.hold
            case .pulse, .change: return changes + replace(owner, with: [])
            default: break
            }
            return changes
        case .sticky, .variable, .light: return []
        }
    }

    private mutating func replace(_ owner: Contributor, with usages: [HIDUsage]) -> [Effect] {
        var changes = held.replace(usages, for: owner)
        switch usages.first {
        case nil:
            releases.removeValue(forKey: owner)
            changes += latched.removeValue(forKey: owner)?.flatMap { held.release($0) } ?? []
        case .some where !sticky.isEmpty && usages.contains(where: { Modifier.flags(for: $0) == nil }): latched[owner, default: []].append(contentsOf: exchange(&sticky, with: [:]).values)
        default: break
        }
        return reconcile(changes)
    }

    private mutating func reconcile(_ changes: [KeyboardReport.Change]) -> [Effect] {
        changes.forEach { change in
            switch change {
            case .pressed(let usage) where Modifier.flags(for: usage) != nil: modifiers.insert(usage)
            case .released(let usage): modifiers.remove(usage)
            default: break
            }
        }
        return changes.isEmpty ? [] : [.keys(changes)]
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputSource {
    fileprivate func event(_ edge: InputEdge, at time: Duration, flags: CGEventFlags = []) -> NormalizedInput {
        NormalizedInput(trigger: trigger, edge: edge, timestamp: time, device: device, modifiers: flags, instance: instance)
    }

    fileprivate func cancel(at time: Duration) -> KeyState.Effect { .reply(.route(event(.cancel, at: time))) }
}

extension InputDecision where Action == KeyboardOutput {
    fileprivate func selecting(_ outputs: [InputEmission<Action>], terminal: Bool) -> Self {
        Self(row: row, event: event, target: target, route: route, emissions: outputs, opening: opening, isTerminal: terminal, interruptsPress: false)
    }
}

extension KeyboardPlan { fileprivate var profiles: [UUID: UUID] { Dictionary(keyboards.compactMap { input in input.profile.map { (input.id, $0) } }, uniquingKeysWith: { _, latest in latest }) } }
