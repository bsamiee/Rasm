internal import Algorithms
internal import CoreGraphics
internal import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

struct Matcher<Action: Codable & Hashable & Sendable>: Sendable {
    struct Step: Sendable {
        let decision: InputRouter<Action>.Decision
        let isInput: Bool
    }

    private struct Control: Hashable, Sendable {
        let device: UUID?
        let trigger: Trigger
        let sender: UInt64?
        let candidate: RuleSnapshot<Action>.Index.Candidate

        init(_ press: Press<Action>) {
            (device, trigger, candidate) = (press.event.device, press.binding.trigger == .anyWheel ? .anyWheel : press.event.trigger, press.candidate)
            sender = press.event.edge == .down ? nil : press.event.instance
        }
    }

    private struct Pending: Sendable {
        let event: PhysicalEvent
        var fallback: Press<Action>?
        var release: PhysicalEvent?
        var interrupted: (time: Duration, cause: Press<Action>.Interruption)?
    }

    var index: RuleSnapshot<Action>.Index {
        didSet {
            combinations.discardPrefixes()
            expires = nil
            released.removeAll(keepingCapacity: true)
            steps.removeAll(keepingCapacity: true)
            pending.append(contentsOf: settle().prior)
        }
    }

    private var context = RuleContext()
    private var combinations = Combinations<Action>()
    private var physical: OrderedDictionary<PhysicalEvent.Source, (event: PhysicalEvent, route: PhysicalEvent.Route)> = [:]
    private var waiting: OrderedDictionary<PhysicalEvent.Source, Pending> = [:]
    private var active: OrderedDictionary<UInt64, Press<Action>> = [:]
    private var ordinal: UInt64 = 0
    private var steps: [Control: (step: DirectionalStep, until: Duration)] = [:]
    private var released: [Control: (time: Duration, until: Duration)] = [:]
    private var expires: Duration?
    private var pending: [Step] = []

    init(index: RuleSnapshot<Action>.Index) { self.index = index }

    var tracksMovement: Bool { index.tracksMovement || active.values.contains { !$0.hasEnded && $0.directsMotion } || waiting.values.contains { $0.fallback?.directsMotion == true } }
    var nextDeadline: Duration? { combinations.deadlines.min().earliest(active.values.lazy.compactMap(\.deadline).min()) }
    var hasPending: Bool { !pending.isEmpty }
    var isIdle: Bool { physical.isEmpty && active.isEmpty && waiting.isEmpty }
    var unposted: CGEventFlags { active.values.reduce(into: CGEventFlags()) { $0.formUnion($1.unposted) } }

    func fallback(for source: PhysicalEvent.Source) -> TriggerBinding<Action>? { waiting[source]?.fallback?.binding }

    private func owner(of source: PhysicalEvent.Source, on edge: PhysicalEvent.Edge) -> UInt64? { active.elements.last { $0.value.owns(source, on: edge) }?.key }

    private func unmatched(_ event: PhysicalEvent, _ route: PhysicalEvent.Route, start: PhysicalEvent? = nil, isTerminal: Bool? = nil, interruptsPress: Bool? = nil) -> InputRouter<Action>.Decision {
        InputRouter<Action>.Decision(event: event, target: .focused, route: route, emissions: [], start: start, isTerminal: isTerminal, interruptsPress: interruptsPress)
    }

    // --- [INPUT]

    mutating func process(_ event: PhysicalEvent, in ambient: inout RuleContext) -> [Step] {
        context = ambient
        let (decision, following) = input(event)
        ambient.variables = context.variables
        return exchange(&pending, with: []) + [Step(decision: decision, isInput: true)] + following
    }

    private mutating func input(_ event: PhysicalEvent) -> (InputRouter<Action>.Decision, [Step]) {
        let source = PhysicalEvent.Source(event)
        switch event.edge {
        case .cancel:
            let decision = finish(event, source: source)
            update(through: event.timestamp)
            return (decision, [])
        case .up:
            update(through: event.timestamp, releasing: source)
            return (finish(event, source: source), [])
        case .down, .change, .pulse: update(through: event.timestamp, includesChordDeadline: false)
        }
        switch (event.edge, physical[source]) {
        case (.down, let original?):
            let repeated = owner(of: source, on: event.edge).flatMap { active[$0]?.repeatInput(event, in: &context) }
            return (repeated ?? unmatched(event, original.route, start: original.event, interruptsPress: false), [])
        case (.change, _):
            switch move(event, source: source) {
            case (let owner, let decision)?:
                interrupt(by: decision.interruptsPress ? .activity : nil, at: event.timestamp, excluding: owner)
                return (decision, [])
            case nil where !event.hasMotion || event.trigger == .movement && !index.tracksMovement: return (unmatched(event, .pass), [])
            case nil: return select(event, from: source)
            }
        case (.down, nil), (.pulse, _), (.up, _), (.cancel, _): return select(event, from: source)
        }
    }

    private mutating func select(_ event: PhysicalEvent, from source: PhysicalEvent.Source) -> (InputRouter<Action>.Decision, [Step]) {
        let isPress = event.interruptsPress && event.edge != .change
        stopTimers(at: isPress ? event.timestamp : nil)
        let choice = Combinations<Action>.Selection(event, in: context, index: index)
        let fallback = choice.candidate.map(choice.press)
        let (match, following) = choice.combines ? receive(choice) : (nil, [])
        let selected = match?.press ?? fallback
        func cause(isEffective: Bool) -> Press<Action>.Interruption? { isPress ? .press(event, winner: selected?.candidate, isEffective: isEffective) : isEffective ? .activity : nil }
        switch selected {
        case let press? where event.edge == .down && followsRelease(press, within: \.debounce):
            physical[source] = (event, .consume)
            combinations.release(source, cancelled: true)
            let resolved = settle()
            pending.append(contentsOf: resolved.prior)
            return (InputRouter<Action>.Decision(event: event, target: press.binding.target, route: .consume, emissions: [], isTerminal: true), resolved.following + following)
        case .some, nil:
            interrupt(by: cause(isEffective: event.interruptsPress && selected?.binding.disposition != .consume), at: event.timestamp, endingAlone: false)
            let count = ordinal
            let decision = commit(event, source: source, selection: choice, match: match, fallback: fallback)
            let own = ordinal == count ? nil : ordinal
            interrupt(by: event.interruptsPress ? nil : decision.interruptsPress ? .activity : nil, at: event.timestamp, excluding: own)
            mark(cause(isEffective: decision.interruptsPress), at: event.timestamp, from: source, excluding: own)
            return (decision, following)
        }
    }

    private mutating func commit(
        _ event: PhysicalEvent, source: PhysicalEvent.Source, selection choice: Combinations<Action>.Selection, match: Combinations<Action>.Match?, fallback: Press<Action>?
    ) -> InputRouter<Action>.Decision {
        let selected = match.map { $0.press.joined(by: $0.members) } ?? fallback
        let decision: InputRouter<Action>.Decision
        switch event.edge {
        case .down where match == nil && !combinations.isIdle:
            waiting[source] = Pending(event: event, fallback: fallback)
            decision = unmatched(event, .deferInput, interruptsPress: choice.interrupts)
        case .down, .up, .change, .pulse, .cancel: decision = selected.map { begin($0, at: event) } ?? unmatched(event, .pass)
        }
        physical[source] = event.edge == .down ? (event, decision.route) : physical[source]
        return decision
    }

    // --- [MOTION]

    private mutating func move(_ event: PhysicalEvent, source: PhysicalEvent.Source) -> (UInt64?, InputRouter<Action>.Decision)? {
        let deferred = waiting.elements.last { key, item in item.fallback?.directsMotion == true && (source == key || event.trigger == .movement && source.follows(key)) }
        switch deferred {
        case let item? where !event.hasMotion || waiting[item.key]?.fallback?.accumulate(event) == false: return (nil, unmatched(event, .deferInput, start: item.value.event))
        case let item?:
            combinations.release(item.key, cancelled: false)
            pending.append(contentsOf: settle().prior)
            fire(through: event.timestamp)
        case nil: return steer(event, source: source)
        }
        return steer(event, source: source)
    }

    private mutating func steer(_ event: PhysicalEvent, source: PhysicalEvent.Source) -> (UInt64?, InputRouter<Action>.Decision)? {
        switch owner(of: source, on: event.edge) {
        case let key?: (active[key]?.move(event, in: &context)).map { decision in (key, decision) }
        case nil: physical[source].map { original in (nil, unmatched(event, original.route, start: original.event)) }
        }
    }

    // --- [PRESSES]

    private func followsRelease(_ press: Press<Action>, within interval: KeyPath<BindingTiming, Duration>) -> Bool {
        released[Control(press)].map { release in (release.time..<release.time.deadline(after: press.timing[keyPath: interval])).contains(press.event.timestamp) } == true
    }

    private func isDouble(_ press: Press<Action>) -> Bool { press.outputs.contains { $0.phase == .doublePress } && followsRelease(press, within: \.doublePress) }

    private mutating func begin(_ initial: Press<Action>, at event: PhysicalEvent? = nil) -> InputRouter<Action>.Decision {
        var press = initial
        let decision: InputRouter<Action>.Decision
        switch press.event.edge {
        case .down:
            let double = isDouble(press)
            released[Control(press)] = nil
            decision = press.begin(double: double, at: event, in: &context)
        case .pulse where press.directsMotion, .change where press.directsMotion:
            let control = Control(press)
            press.step = steps[control]?.step ?? DirectionalStep()
            decision = press.move(press.event, in: &context)
            let time = press.event.timestamp
            let until = time.deadline(after: press.timing.stepPause)
            let isKept = until > time && press.step.deadline == nil
            steps[control] = isKept ? (press.step, until) : nil
            expires = isKept ? min(expires ?? until, until) : expires
        case .pulse, .change, .up, .cancel: decision = press.begin(double: false, in: &context)
        }
        ordinal &+= 1
        active[ordinal] = press.retainedPress
        return decision
    }

    private mutating func advance(_ key: UInt64, to time: Duration) -> [Step] {
        var decisions: [Step] = []
        while let decision = active[key]?.advance(to: time, in: &context) { decisions.append(Step(decision: decision, isInput: false)) }
        active[key] = active[key]?.retainedPress
        return decisions
    }

    private mutating func disturb(_ key: UInt64, by cause: Press<Action>.Interruption, at time: Duration) -> [Step] {
        let interrupted = active[key]?.interrupt(by: cause, at: time, in: &context)
        active[key] = active[key]?.retainedPress
        return [interrupted].compactMap(\.self).map { Step(decision: $0, isInput: false) }
    }

    private mutating func resume(_ press: Press<Action>, interrupted: (time: Duration, cause: Press<Action>.Interruption)?) -> [Step] {
        let result = begin(press)
        let opening = Step(decision: press.result(press.event, result.emissions, routing: result.route == .pass ? .replay : result.route, isTerminal: result.isTerminal), isInput: true)
        switch interrupted {
        case (let time, let cause)?:
            let key = ordinal
            let due = advance(key, to: time)
            let stopped = cause.stopsTimers ? active[key]?.stopTimers(at: time, in: &context) : nil
            let disturbed = disturb(key, by: cause, at: time)
            active[key]?.endAlone(by: cause, at: time)
            return [opening] + due + [stopped].compactMap(\.self).map { Step(decision: $0, isInput: false) } + disturbed
        case nil: return [opening]
        }
    }

    private mutating func release(_ event: PhysicalEvent, source: PhysicalEvent.Source) -> [InputRouter<Action>.Decision] {
        let owners = active.elements.reversed().compactMap { $0.value.owns(source, on: event.edge) ? $0.key : nil }
        return owners.compactMap { key -> InputRouter<Action>.Decision? in
            let result = active[key]?.end(event, in: &context)
            remember(event.edge == .up && active[key]?.hasEnded == true ? active[key] : nil, releasedAt: event.timestamp)
            active[key] = active[key]?.retainedPress
            return result
        }
    }

    private mutating func remember(_ press: Press<Action>?, releasedAt time: Duration) {
        switch press {
        case let press?:
            let double = press.outputs.contains { $0.phase == .doublePress } ? press.timing.doublePress : .zero
            let until = time.deadline(after: max(press.timing.debounce, double))
            released[Control(press)] = until > time ? (time, until) : nil
            expires = until > time ? min(expires ?? until, until) : expires
        case nil: return
        }
    }

    // --- [COMBINATIONS]

    private var blocked: Int { waiting.keys.firstIndex { combinations.contains($0) } ?? waiting.count }

    private mutating func receive(_ selection: Combinations<Action>.Selection) -> (Combinations<Action>.Match?, [Step]) {
        combinations.receive(selection)
        let resolved = settle(current: PhysicalEvent.Source(selection.event))
        pending.append(contentsOf: resolved.prior)
        return (resolved.winner, resolved.following)
    }

    private mutating func settle(current: PhysicalEvent.Source? = nil, releasing: PhysicalEvent.Source? = nil) -> (winner: Combinations<Action>.Match?, prior: [Step], following: [Step]) {
        let ready = combinations.resolve()
        let winner = current.flatMap { source in ready.first { $0.members.contains(source) } }
        let limit = blocked
        let settled = waiting.keys.enumerated().filter { index, source in ready.contains { $0.members.contains(source) } || index < limit && source != releasing }.map(\.element)
        let releases = settled.compactMap { waiting[$0]?.release }.sorted { $0.timestamp < $1.timestamp }
        let start = winner.map { PhysicalEvent.Source($0.press.event) }
        let answers = settled.map { source in answer(source, among: ready, excluding: start) }
        let split = start.flatMap(settled.firstIndex(of:)) ?? settled.endIndex
        let unsettled = ready.filter { match in current.map(match.members.contains) != true && !settled.contains(PhysicalEvent.Source(match.press.event)) }
        let openings = unsettled.flatMap { resume($0.press.joined(by: $0.members), interrupted: $0.interrupted) }
        let endings = releases.flatMap { event -> [Step] in
            let source = PhysicalEvent.Source(event)
            let original = physical.removeValue(forKey: source)
            let decisions = release(event, source: source)
            return (decisions.isEmpty ? [unmatched(event, original?.route ?? .consume, start: original?.event)] : decisions).map { Step(decision: $0, isInput: true) }
        }
        let (before, after) = (answers[..<split].flatMap(\.self), answers[split...].flatMap(\.self))
        return winner == nil ? (nil, before + openings + endings, []) : (winner, before + openings, after + endings)
    }

    private mutating func answer(_ source: PhysicalEvent.Source, among ready: [Combinations<Action>.Match], excluding start: PhysicalEvent.Source?) -> [Step] {
        let match = ready.first { $0.members.contains(source) }
        switch (waiting.removeValue(forKey: source), match) {
        case (nil, _): return []
        case (let item?, nil):
            let passes = (item.fallback?.route ?? .pass) == .pass
            let decisions = item.fallback.map { resume($0, interrupted: item.interrupted) } ?? [Step(decision: unmatched(item.event, .replay, isTerminal: true, interruptsPress: false), isInput: true)]
            physical[source]?.route = passes ? .pass : decisions.last?.decision.route ?? .consume
            return decisions
        case (let item?, let match?):
            let passes = match.press.route == .pass
            physical[source]?.route = passes ? .pass : .consume
            switch PhysicalEvent.Source(match.press.event) {
            case source where source == start: return []
            case source: return resume(match.press.joined(by: match.members), interrupted: match.interrupted)
            default: return [Step(decision: unmatched(item.event, passes ? .replay : .consume, isTerminal: true, interruptsPress: false), isInput: true)]
            }
        }
    }

    private mutating func finish(_ event: PhysicalEvent, source: PhysicalEvent.Source) -> InputRouter<Action>.Decision {
        combinations.release(source, cancelled: event.edge == .cancel)
        pending.append(contentsOf: settle(releasing: source).prior)
        switch waiting[source] {
        case let held? where event.edge == .up && waiting.index(forKey: source).map { $0 >= blocked } == true:
            waiting[source]?.release = event
            return unmatched(event, .deferInput, start: held.event)
        case .some, nil: return close(event, source: source)
        }
    }

    private mutating func close(_ event: PhysicalEvent, source: PhysicalEvent.Source) -> InputRouter<Action>.Decision {
        let original = physical.removeValue(forKey: source)
        let deferred = waiting.removeValue(forKey: source)
        let resumed: [Step] =
            switch (event.edge, deferred?.fallback) {
            case (.up, let press?) where press.route != .pass: resume(press, interrupted: deferred?.interrupted)
            case (.up, _), (.down, _), (.change, _), (.pulse, _), (.cancel, _): []
            }
        pending.append(contentsOf: resumed)
        fire(through: event.timestamp)
        let decisions = release(event, source: source)
        pending.append(contentsOf: decisions.dropLast().map { Step(decision: $0, isInput: false) })
        switch (decisions.last, deferred?.fallback) {
        case (let result?, _): return result
        case (nil, let press?) where event.edge == .up:
            remember(press, releasedAt: event.timestamp)
            return press.result(event, [], routing: .replay, isTerminal: true)
        default:
            let route: PhysicalEvent.Route = deferred == nil ? original?.route ?? .pass : event.edge == .up ? .replay : .consume
            return unmatched(event, route, start: original?.event)
        }
    }

    // --- [INTERRUPTION]

    mutating func interrupt(at time: Duration, in ambient: inout RuleContext) -> [Step] {
        context = ambient
        update(through: time)
        combinations.interrupt(at: time)
        pending.append(contentsOf: settle().prior)
        interrupt(by: .activity, at: time)
        mark(.activity, at: time)
        ambient.variables = context.variables
        return exchange(&pending, with: [])
    }

    private mutating func stopTimers(at time: Duration?) {
        switch time {
        case nil: return
        case let time?:
            fire(through: time)
            let stopped = active.keys.compactMap { key in active[key]?.stopTimers(at: time, in: &context) }
            active = active.compactMapValues(\.retainedPress)
            pending.append(contentsOf: stopped.map { Step(decision: $0, isInput: false) })
        }
    }

    private mutating func interrupt(by cause: Press<Action>.Interruption?, at time: Duration, endingAlone: Bool = true, excluding owner: UInt64? = nil) {
        switch cause {
        case nil: return
        case let cause?:
            fire(through: time)
            let disturbed = active.keys.filter { $0 != owner }.flatMap { disturb($0, by: cause, at: time) }
            active.keys.filter { endingAlone && $0 != owner }.forEach { active[$0]?.endAlone(by: cause, at: time) }
            pending.append(contentsOf: disturbed)
        }
    }

    private mutating func mark(_ cause: Press<Action>.Interruption?, at time: Duration, from source: PhysicalEvent.Source? = nil, excluding owner: UInt64? = nil) {
        switch cause {
        case nil: return
        case let cause?:
            combinations.markInterruption(cause, at: time, excluding: source)
            waiting = waiting.mapKeyedValues { key, item in
                var next = item
                next.interrupted = item.interrupted ?? (key != source && time >= item.event.timestamp ? (time, cause) : nil)
                return next
            }
            active.keys.filter { $0 != owner }.forEach { active[$0]?.endAlone(by: cause, at: time) }
        }
    }

    // --- [TIME]

    mutating func advance(to time: Duration, in ambient: inout RuleContext) -> [Step] {
        context = ambient
        update(through: time)
        ambient.variables = context.variables
        return exchange(&pending, with: [])
    }

    private mutating func update(through time: Duration, releasing: PhysicalEvent.Source? = nil, includesChordDeadline: Bool = true) {
        expireHistory(at: time)
        let expirations = combinations.deadlines.filter { $0 < time || includesChordDeadline && $0 == time }.uniqued().sorted().flatMap { deadline in
            combinations.expire(at: deadline)
            return settle(releasing: releasing).prior.map { (time: deadline, step: $0) }
        }
        fire(through: time, resolutions: expirations)
    }

    private mutating func expireHistory(at time: Duration) {
        switch expires {
        case let earliest? where earliest <= time:
            released = released.filter { $0.value.until > time }
            steps = steps.filter { $0.value.until > time }
            expires = chain(released.values.lazy.map(\.until), steps.values.lazy.map(\.until)).min()
        default: return
        }
    }

    private mutating func fire(through time: Duration, resolutions: [(time: Duration, step: Step)] = []) {
        let due = active.elements.compactMap { key, press in press.deadline.flatMap { $0 <= time ? key : nil } }
        let timed = due.flatMap { advance($0, to: time) }.map { step in
            let ready = resolutions.first { $0.step.decision.bindingID == step.decision.bindingID && $0.step.decision.start == step.decision.start }
            return (time: max(ready?.time ?? .zero, step.decision.event.timestamp), step: step)
        }
        func arrival(_ step: Step) -> (Duration, Int) {
            let event = step.decision.start
            return (event.timestamp, physical.index(forKey: PhysicalEvent.Source(event)) ?? .max)
        }
        let ordered = chain(resolutions, timed).sorted { first, second in first.time == second.time ? arrival(first.step) < arrival(second.step) : first.time < second.time }
        pending.append(contentsOf: ordered.lazy.map(\.step))
    }

    mutating func cancel(device: UUID?, in ambient: inout RuleContext) -> [Step] {
        func applies(_ source: PhysicalEvent.Source) -> Bool { device == nil || source.device == device }
        context = ambient
        combinations.cancel(device: device)
        steps = steps.filter { device != nil && $0.key.device != device }
        released = released.filter { device != nil && $0.key.device != device }
        let owners = active.elements.reversed().compactMap { key, press -> (UInt64, PhysicalEvent)? in
            let member = press.members.first(where: applies)
            return applies(PhysicalEvent.Source(press.event)) || member != nil ? (key, member.flatMap { physical[$0]?.event } ?? press.event) : nil
        }
        let cancelled = owners.compactMap { key, start -> Step? in
            active.removeValue(forKey: key).flatMap { item in
                var (press, event) = (item, start)
                event.edge = .cancel
                return item.hasEnded ? nil : Step(decision: press.end(event, in: &context), isInput: physical[PhysicalEvent.Source(start)] != nil)
            }
        }
        let ended = Set(cancelled.lazy.map { PhysicalEvent.Source($0.decision.event) })
        let remaining = physical.keys.reversed().filter(applies).compactMap { source -> Step? in
            waiting[source] = nil
            return physical.removeValue(forKey: source).flatMap { item in
                var event = item.event
                event.edge = .cancel
                return ended.contains(source) ? nil : Step(decision: unmatched(event, item.route == .pass ? .pass : .consume, start: item.event), isInput: true)
            }
        }
        let resolved = exchange(&pending, with: []) + cancelled + remaining + settle().prior
        ambient.variables = context.variables
        return resolved
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension OrderedDictionary {
    fileprivate func mapKeyedValues<Mapped>(_ transform: (Key, Value) -> Mapped) -> OrderedDictionary<Key, Mapped> {
        OrderedDictionary<Key, Mapped>(uniqueKeysWithValues: elements.map { ($0.key, transform($0.key, $0.value)) })
    }
}
