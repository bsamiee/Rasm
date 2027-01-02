internal import Algorithms
internal import CoreGraphics
internal import CoreHID
internal import Foundation
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

struct Press<Action: Codable & Hashable & Sendable>: Sendable {
    enum Interruption: Sendable {
        case activity
        case press(PhysicalEvent, winner: RuleSnapshot<Action>.Index.Candidate?, isEffective: Bool)

        var stopsTimers: Bool {
            switch self {
            case .activity: false
            case .press: true
            }
        }

        var endsAlone: Bool {
            switch self {
            case .activity: true
            case .press(_, _, let isEffective): isEffective
            }
        }
    }

    private struct Tail: Sendable {
        let emission: InputRouter<Action>.Emission
        let repeatAt: Duration?
    }

    let candidate: RuleSnapshot<Action>.Index.Candidate
    let event: PhysicalEvent
    private(set) var members: [PhysicalEvent.Source]
    private(set) var directsMotion: Bool
    var step = DirectionalStep()
    private(set) var unposted: CGEventFlags = []
    private(set) var route: PhysicalEvent.Route
    private var isActive: Bool
    private var isAlone = true
    private var isInterrupted = false
    private var isReplaced = false
    private var hasHeld = false
    private var isHalted = false
    private var tail: Tail?
    private let origin: RuleContext
    private let mandatory: CGEventFlags
    private let retained: CGEventFlags
    private var holdAt: Duration?
    private var delayAt: Duration?

    var binding: TriggerBinding<Action> { candidate.binding }
    var timing: BindingTiming { candidate.timing }
    var outputs: [TriggerBinding<Action>.Output] { candidate.outputs }

    init(_ candidate: RuleSnapshot<Action>.Index.Candidate, event: PhysicalEvent, context: RuleContext) {
        let (settings, outputs, binding) = (candidate.timing, candidate.outputs, candidate.binding)
        let match = candidate.pattern.match(event.modifiers)
        let motion = outputs.contains(where: \.phase.directsMotion)
        let holding = event.edge == .down && outputs.contains { $0.phase == .held }
        let delayed = outputs.contains { $0.phase == .delayed || $0.phase == .cancelled }
        (self.candidate, self.event, origin) = (candidate, event, context)
        (mandatory, retained) = (match?.matched ?? [], match?.remaining ?? event.modifiers)
        (isActive, directsMotion) = (event.edge == .down, motion)
        members = event.edge == .down ? [PhysicalEvent.Source(event)] : []
        holdAt = holding ? event.timestamp.deadline(after: settings.longPress) : nil
        delayAt = delayed ? event.timestamp.deadline(after: settings.delay) : nil
        route =
            switch (binding.disposition, binding.trigger) {
            case (.pass, _): .pass
            case (.consume, _), (.run, .chord): .consume
            case (.run, _) where !binding.isExclusive || outputs.contains(where: { $0.phase == .pressed }): .consume
            case (.run, _) where event.edge != .down: motion || delayed ? .consume : .pass
            case (.run, _) where motion || holding: .deferInput
            case (.run, _) where outputs.allSatisfy({ $0.phase == .doublePress }): .pass
            case (.run, _): .consume
            }
    }

    // --- [STATE]

    var deadline: Duration? { holdAt.earliest(delayAt).earliest(tail?.repeatAt).earliest(step.deadline) }
    var hasEnded: Bool { members.isEmpty && !isActive }
    var retainedPress: Self? { hasEnded && deadline == nil ? nil : self }

    private var awaitsLastRelease: Bool { outputs.contains { $0.phase == .allReleased } }
    private var cadence: Duration? { timing.repeatInterval.flatMap { $0 > .zero ? $0 : nil } }

    func owns(_ source: PhysicalEvent.Source, on edge: PhysicalEvent.Edge) -> Bool {
        let start = PhysicalEvent.Source(event)
        let held = members.contains(source)
        return switch edge {
        case .down: held && start == source
        case .change where step.deadline != nil && !isActive: start.device == source.device && start.instance == source.instance && binding.trigger.matches(source.trigger)
        case .change where !held && source.trigger == .movement && !members.isEmpty && directsMotion: members.contains(where: source.follows)
        case .change, .up, .pulse, .cancel: held
        }
    }

    func joined(by sources: [PhysicalEvent.Source]) -> Self {
        var next = self
        next.members = isActive ? sources : []
        return next
    }

    private func scope(_ context: RuleContext) -> RuleContext {
        var next = context
        (next.device, next.profile, next.keyboardType, next.isChanged) = (origin.device, origin.profile, origin.keyboardType, origin.isChanged)
        return next
    }

    func result(
        _ input: PhysicalEvent, _ emissions: [InputRouter<Action>.Emission], routing: PhysicalEvent.Route? = nil, isTerminal: Bool? = nil, suppressing extra: CGEventFlags = [],
        interruptsPress: Bool = false
    ) -> InputRouter<Action>.Decision {
        InputRouter<Action>.Decision(
            bindingID: binding.id, event: input, target: binding.target, route: routing ?? route, emissions: emissions, start: event, mandatory: mandatory.union(extra),
            isTerminal: isTerminal ?? !isActive, interruptsPress: interruptsPress)
    }

    private func interrupts(_ input: PhysicalEvent, _ emitted: [InputRouter<Action>.Emission]) -> Bool {
        let hasEffect = emitted.contains { emission in
            switch candidate.projection(emission.output.action) {
            case .event(let trigger, let flags): trigger.usage?.usage != 0 || !flags.union(emission.output.flags).isEmpty
            case .input, .assignment, .effect: true
            }
        }
        return binding.disposition != .consume && (input.interruptsPress ? hasEffect || route != .consume : input.edge == .change && !emitted.isEmpty)
    }

    private func timedEvent(at time: Duration) -> PhysicalEvent {
        var input = event
        (input.timestamp, input.edge) = (time, isActive ? .down : .pulse)
        return input
    }

    // --- [OUTPUTS]

    private func outputs(in phases: BindingPhase...) -> [TriggerBinding<Action>.Output] { outputs.filter { phases.contains($0.phase) } }

    private func inputs(of output: TriggerBinding<Action>.Output) -> [Trigger?] {
        switch candidate.projection(output.action) {
        case .input: event.edge == .down ? members.map(\.trigger) : [event.trigger]
        case .event, .assignment, .effect: [nil]
        }
    }

    private mutating func post(
        _ list: [TriggerBinding<Action>.Output], holds: Bool = false, replaying: Bool = false, at time: Duration, in context: inout RuleContext
    ) -> [InputRouter<Action>.Emission] {
        let current = scope(context)
        let eligible = isHalted ? [] : list.filter { $0.condition.matches(current) }
        let steps = eligible.flatMap { output in inputs(of: output).map { (output: output, trigger: $0) } }
        let emissions = steps.enumerated().map { index, item in
            InputRouter<Action>.Emission(
                output: item.output, edge: holds && !item.output.taps && index == steps.count - 1 ? .down : .pulse, trigger: item.trigger, modifiers: replaying ? retained : nil)
        }
        context.apply(emissions, as: candidate.projection)
        tail = emissions.last(where: { $0.edge == .down }).map { Tail(emission: $0, repeatAt: $0.output.repeats ? firstRepeat(after: time) : nil) } ?? tail
        isHalted = isHalted || eligible.contains(where: \.halt)
        route = emissions.isEmpty ? route : .consume
        return emissions
    }

    private func firstRepeat(after time: Duration) -> Duration? {
        let next = cadence.map { interval in time.deadline(after: timing.repeatDelay ?? interval) }
        return next.flatMap { $0 > time ? $0 : nil }
    }

    private mutating func release(_ edge: PhysicalEvent.Edge, in context: inout RuleContext) -> [InputRouter<Action>.Emission] {
        let released = tail.take().map { [$0.emission.ending(with: edge)] } ?? []
        context.apply(released, as: candidate.projection)
        return released
    }

    // --- [INPUT]

    mutating func begin(double: Bool, at instant: PhysicalEvent? = nil, in context: inout RuleContext) -> InputRouter<Action>.Decision {
        let input = instant ?? event
        let current = scope(context)
        let waiting = outputs.filter { isActive && $0.phase == .pressed && $0.lazy && $0.condition.matches(current) }
        unposted = CGEventFlags(waiting.map { candidate.projection($0.action).modifierFlags.union($0.flags) })
        let emitted = post(outputs.filter { $0.phase == .pressed && !$0.lazy || double && $0.phase == .doublePress }, holds: isActive, at: input.timestamp, in: &context)
        return result(input, emitted, interruptsPress: interrupts(input, emitted))
    }

    mutating func accumulate(_ input: PhysicalEvent) -> Bool {
        var next = step
        let ready = responds(to: next.take(input, timing: timing))
        step = ready ? step : next
        return ready
    }

    private func responds(to directions: [BindingPhase]) -> Bool { outputs.contains { $0.phase == .changed || directions.contains($0.phase) } }

    mutating func move(_ input: PhysicalEvent, in context: inout RuleContext) -> InputRouter<Action>.Decision {
        let steers = directsMotion && input.hasMotion && !(route == .deferInput && holdAt == input.timestamp)
        let directions = steers ? step.take(input, timing: timing) : []
        let starts = isActive ? [] : outputs.filter { $0.phase == .pressed && !$0.lazy }
        let prior = post(starts, at: input.timestamp, in: &context)
        let emitted = prior + steer(toward: directions, changing: steers, at: input.timestamp, in: &context)
        return result(input, emitted, interruptsPress: interrupts(input, emitted))
    }

    private mutating func steer(toward directions: [BindingPhase], changing: Bool, at time: Duration, in context: inout RuleContext) -> [InputRouter<Action>.Emission] {
        let commits = isActive && !isInterrupted && (changing || !directions.isEmpty) && responds(to: directions)
        let cancelled = commits ? cancelTimers(at: time, in: &context) + follow(at: time, in: &context) : []
        let moved = directions.flatMap { direction in outputs.filter { $0.phase == direction } }
        let emitted = post((changing ? outputs(in: .changed) : []) + moved, at: time, in: &context)
        let pause = time.deadline(after: timing.stepPause)
        step = emitted.contains { $0.output.phase.isDirection } ? (isActive || timing.sampling == nil ? .cooldown(until: pause) : .sampledCooldown(until: pause)) : step
        return cancelled + emitted
    }

    private mutating func cancelTimers(at time: Duration, in context: inout RuleContext) -> [InputRouter<Action>.Emission] {
        let isPending = delayAt.map { time < $0 } == true
        (holdAt, delayAt) = (nil, nil)
        return isPending ? post(outputs(in: .cancelled), replaying: true, at: time, in: &context) : []
    }

    private mutating func follow(at time: Duration, in context: inout RuleContext) -> [InputRouter<Action>.Emission] {
        let opens = isActive && !isInterrupted
        (isInterrupted, unposted) = (true, [])
        let lazy = opens ? post(outputs.filter { $0.phase == .pressed && $0.lazy }, holds: true, at: time, in: &context) : []
        return lazy + (opens ? post(outputs(in: .followedBy), at: time, in: &context) : [])
    }

    private mutating func replace(
        for follower: PhysicalEvent, winner: RuleSnapshot<Action>.Index.Candidate?, in context: inout RuleContext
    ) -> (emitted: [InputRouter<Action>.Emission], mandatory: CGEventFlags) {
        let isReached = isActive && !isReplaced && winner.map { !$0.precedes(candidate) } ?? true
        let entries = isReached ? outputs(in: .otherKey).chunked { $0.otherKeys == $1.otherKeys && $0.group == $1.group } : []
        let chosen = entries.firstNonNil { entry -> (outputs: [TriggerBinding<Action>.Output], flags: CGEventFlags)? in
            let patterns = entry.first?.otherKeys ?? []
            let flags: CGEventFlags? = patterns.isEmpty ? CGEventFlags() : patterns.first { $0.matches(follower) }.flatMap { $0.match(follower.modifiers)?.matched }
            return flags.map { (Array(entry), $0) }
        }
        switch chosen {
        case let entry?:
            isReplaced = true
            let released = release(.up, in: &context)
            return (released + post(entry.outputs, holds: true, at: follower.timestamp, in: &context), entry.flags)
        case nil: return ([], [])
        }
    }

    mutating func stopTimers(at time: Duration, in context: inout RuleContext) -> InputRouter<Action>.Decision? {
        let emitted = time < event.timestamp ? [] : cancelTimers(at: time, in: &context)
        return emitted.isEmpty ? nil : result(timedEvent(at: time), emitted)
    }

    mutating func interrupt(by cause: Interruption, at time: Duration, in context: inout RuleContext) -> InputRouter<Action>.Decision? {
        let followed = time >= event.timestamp && cause.endsAlone ? follow(at: time, in: &context) : []
        let replaced: (emitted: [InputRouter<Action>.Emission], mandatory: CGEventFlags) =
            switch cause {
            case .press(let follower, let winner, _) where time >= event.timestamp: replace(for: follower, winner: winner, in: &context)
            case .press, .activity: ([], [])
            }
        let emitted = followed + replaced.emitted
        return emitted.isEmpty ? nil : result(timedEvent(at: time), emitted, suppressing: replaced.mandatory)
    }

    mutating func endAlone(by cause: Interruption, at time: Duration) { isAlone = isAlone && !(cause.endsAlone && time >= event.timestamp) }

    mutating func end(_ input: PhysicalEvent, in context: inout RuleContext) -> InputRouter<Action>.Decision {
        let isCancelled = input.edge == .cancel
        members = isCancelled ? [] : members.filter { $0 != PhysicalEvent.Source(input) }
        let finishes = isActive && (isCancelled || members.isEmpty || binding.chordOptions?.endsOn != .last)
        let releases = finishes ? release(isCancelled ? .cancel : .up, in: &context) : []
        let isTap = finishes && !isCancelled && isAlone && !(binding.isExclusive && hasHeld) && input.timestamp >= event.timestamp && input.timestamp < event.timestamp.deadline(after: timing.tapAlone)
        (isActive, unposted) = finishes ? (false, []) : (isActive, unposted)
        (holdAt, delayAt) = (finishes ? nil : holdAt, isCancelled ? nil : delayAt)
        step = finishes ? .idle : step
        let taps = isTap ? post(outputs(in: .alone), replaying: true, at: input.timestamp, in: &context) : []
        let after = finishes && !isCancelled ? post(outputs(in: .released), at: input.timestamp, in: &context) : []
        let last = members.isEmpty && !isCancelled ? post(outputs(in: .allReleased), at: input.timestamp, in: &context) : []
        members = isActive || awaitsLastRelease ? members : []
        route =
            switch route {
            case .deferInput where finishes: isCancelled || delayAt != nil ? .consume : .replay
            case .deferInput, .pass, .consume, .replay: route
            }
        return result(input, releases + taps + after + last, routing: finishes ? route : route == .pass ? .pass : .consume, isTerminal: hasEnded)
    }

    // --- [TIME]

    mutating func repeatInput(_ input: PhysicalEvent, in context: inout RuleContext) -> InputRouter<Action>.Decision {
        let repeated = cadence == nil ? tail.flatMap { $0.emission.output.repeats ? [$0.emission.repeated] : nil } ?? [] : []
        context.apply(repeated, as: candidate.projection)
        return result(input, repeated)
    }

    mutating func advance(to time: Duration, in context: inout RuleContext) -> InputRouter<Action>.Decision? {
        switch deadline {
        case let due? where due <= time:
            let (holds, delays, repeats) = (holdAt == due, delayAt == due, tail?.repeatAt == due)
            (holdAt, delayAt) = (holds ? nil : holdAt, delays ? nil : delayAt)
            directsMotion = directsMotion && !(holds && route == .deferInput)
            let held = holds ? hold(at: due, in: &context) : []
            let late = delays ? post(outputs(in: .delayed), replaying: true, at: due, in: &context) : []
            let directions = step.expire(at: due, timing: timing)
            let steered = directions.isEmpty ? [] : steer(toward: directions, changing: false, at: due, in: &context)
            let repeated = repeats ? tail.map { [$0.emission.repeated] } ?? [] : []
            let next = cadence.map { time.deadline(after: $0) }.flatMap { $0 > time ? $0 : nil }
            tail = tail.map { last in Tail(emission: last.emission, repeatAt: repeats ? next : last.repeatAt) }
            context.apply(repeated, as: candidate.projection)
            return result(timedEvent(at: due), held + late + steered + repeated)
        case .some, nil: return nil
        }
    }

    private mutating func hold(at time: Duration, in context: inout RuleContext) -> [InputRouter<Action>.Emission] {
        let released = release(.up, in: &context)
        let emitted = post(outputs(in: .held), holds: isActive, at: time, in: &context)
        hasHeld = !emitted.isEmpty
        return released + emitted
    }
}

enum DirectionalStep: Sendable {
    case idle
    case collecting(start: Duration, distance: SIMD2<Double>)
    case cooldown(until: Duration)
    case sampling(until: Duration, distance: SIMD2<Double>, trigger: Trigger)
    case sampledCooldown(until: Duration)

    init() { self = .idle }

    var deadline: Duration? {
        switch self {
        case .sampling(let until, _, _), .sampledCooldown(let until): until
        case .idle, .collecting, .cooldown: nil
        }
    }

    mutating func take(_ input: PhysicalEvent, timing: BindingTiming) -> [BindingPhase] {
        let (time, delta) = (input.timestamp, input.delta)
        let sample: (start: Duration, distance: SIMD2<Double>)
        switch (self, timing.sampling.flatMap { $0 > .zero ? $0 : nil }) {
        case (.cooldown(let until), _) where time < until, (.sampledCooldown(let until), _) where time < until, (.collecting(let until, _), _) where time < until: return []
        case (.sampling(let until, let distance, let trigger), _) where time < until:
            self = .sampling(until: until, distance: distance + delta, trigger: trigger)
            return []
        case (_, let interval?):
            self = .sampling(until: time.deadline(after: interval), distance: delta, trigger: input.trigger)
            return []
        case (.collecting(let start, let distance), nil) where time < start.deadline(after: timing.stepPause): sample = (start, distance + delta)
        case (_, nil): sample = (time, delta)
        }
        let isValid = delta != .zero && sample.distance.x.isFinite && sample.distance.y.isFinite
        self = isValid ? .collecting(start: sample.start, distance: sample.distance) : self
        return isValid ? Self.directions(of: sample.distance, on: input.trigger, timing: timing) : []
    }

    mutating func expire(at time: Duration, timing: BindingTiming) -> [BindingPhase] {
        switch self {
        case .sampling(let until, let distance, let trigger) where until <= time:
            self = .idle
            return Self.directions(of: distance, on: trigger, timing: timing)
        case .sampledCooldown(let until) where until <= time:
            self = .idle
            return []
        case .idle, .collecting, .cooldown, .sampling, .sampledCooldown: return []
        }
    }

    private static func directions(of distance: SIMD2<Double>, on trigger: Trigger, timing: BindingTiming) -> [BindingPhase] {
        let axes: [(travel: Double, phase: BindingPhase)] = [(abs(distance.x), distance.x > 0 ? .right : .left), (abs(distance.y), distance.y > 0 ? .down : .up)]
        let (threshold, chosen) = trigger.isWheel ? (timing.wheelDistance, axes[...]) : (timing.dragDistance, axes[0].travel >= axes[1].travel ? axes[..<1] : axes[1...])
        return chosen.filter { $0.travel > 0 && $0.travel >= threshold }.map(\.phase)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension ActionProjection {
    var modifierFlags: CGEventFlags {
        switch self {
        case .event(let trigger, let flags): trigger.usage.flatMap(Modifier.flags(for:)).map(flags.union) ?? flags
        case .input, .assignment, .effect: []
        }
    }
}

extension RuleContext {
    mutating func apply<Action>(_ emissions: [InputRouter<Action>.Emission], as projection: (Action) -> ActionProjection) {
        emissions.forEach { emission in
            switch projection(emission.output.action) {
            case .assignment(let assignment): apply(assignment, edge: emission.edge)
            case .event, .input, .effect: return
            }
        }
    }
}

extension InputRouter.Emission {
    var repeated: Self { Self(output: output, edge: .pulse, trigger: trigger, modifiers: modifiers, accompanying: accompanying) }

    func ending(with edge: PhysicalEvent.Edge) -> Self { Self(output: output, edge: edge, press: press, trigger: trigger, modifiers: modifiers, accompanying: accompanying) }
}

extension Duration {
    func deadline(after interval: Duration) -> Duration {
        let sum = attoseconds.addingReportingOverflow(max(interval, .zero).attoseconds)
        return Duration(attoseconds: sum.overflow ? .max : sum.partialValue)
    }
}

extension Duration? {
    func earliest(_ other: Self) -> Self {
        switch (self, other) {
        case (let first?, let second?): min(first, second)
        case (.some, nil), (nil, .some), (nil, nil): self ?? other
        }
    }
}
