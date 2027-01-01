internal import Algorithms
public import Foundation
internal import OrderedCollections

// --- [TYPES] ---------------------------------------------------------------------------

public struct Matcher<Action: Codable & Hashable & Sendable>: Sendable {
    private struct Control: Hashable, Sendable {
        let device: UUID?
        let trigger: InputTrigger
        let sender: UInt64?
        let candidate: RuleSnapshot<Action>.Index.Candidate

        init(_ press: InputPress<Action>) {
            (device, trigger, candidate) = (press.event.device, press.event.trigger, press.candidate)
            sender = press.event.edge == .down ? nil : press.event.instance
        }
    }

    private struct Pending: Sendable {
        let event: NormalizedInput
        var fallback: InputPress<Action>?
        var interrupted: Duration?
    }

    private struct Active: Sendable {
        var press: InputPress<Action>
        var members: [InputSource]?

        var ended: Bool { members?.isEmpty == true }
        var retained: Self? { ended && press.deadline == nil ? nil : self }

        func owns(_ source: InputSource, on edge: InputEdge) -> Bool {
            let opening = InputSource(press.event)
            let held = members?.contains(source) ?? (opening == source)
            return switch edge {
            case .down: held && opening == source
            case .change where !held && source.trigger == .movement && !ended && press.directsMotion: members?.contains(where: source.follows) ?? source.follows(opening)
            default: held
            }
        }

        mutating func release(_ event: NormalizedInput) -> InputDecision<Action> {
            switch members {
            case let remaining? where event.edge == .up:
                let options = press.candidate.row.chordOptions ?? ChordOptions()
                let source = InputSource(event)
                let expected: InputSource? =
                    switch options.releaseOrder {
                    case .any: nil
                    case .forward: remaining.first
                    case .reverse: remaining.last
                    }
                members?.removeAll { $0 == source }
                switch expected {
                case let required? where required != source:
                    var cancel = event
                    cancel.edge = .cancel
                    members = []
                    return press.end(cancel)
                default:
                    switch options.endsOn {
                    case .last where !ended: return press.result(event, [], routing: press.row.disposition == .pass ? .pass : .consume, isTerminal: false)
                    case .first, .last: break
                    }
                }
            default: break
            }
            members = []
            return press.end(event)
        }

        mutating func advance(to time: Duration) -> [InputDecision<Action>] {
            var current = press
            let values = Array(sequence(state: ()) { _ in current.advance(to: time) })
            press = current
            return values
        }
    }

    public var index: RuleSnapshot<Action>.Index {
        didSet {
            combinations.discardPrefixes()
            expires = nil
            released.removeAll(keepingCapacity: true)
            steps.removeAll(keepingCapacity: true)
            let resolved = settle()
            pending.append(contentsOf: resolved.prior)
        }
    }

    private let substitution: @Sendable (Action) -> InputTrigger?
    private var combinations = Combinations<Action>()
    private var physical: OrderedDictionary<InputSource, (event: NormalizedInput, route: InputRouteDecision)> = [:]
    private var waiting: OrderedDictionary<InputSource, Pending> = [:]
    private var active: OrderedDictionary<UInt64, Active> = [:]
    private var ordinal: UInt64 = 0
    private var steps: [Control: (step: DirectionalStep, until: Duration)] = [:]
    private var released: [Control: (time: Duration, until: Duration)] = [:]
    private var expires: Duration?
    private var pending: [InputDecision<Action>] = []

    public init(snapshot: RuleSnapshot<Action>, substitution: @escaping @Sendable (Action) -> InputTrigger? = { _ in nil }) {
        self.init(index: RuleSnapshot.Index(snapshot), substitution: substitution)
    }

    public init(index: RuleSnapshot<Action>.Index, substitution: @escaping @Sendable (Action) -> InputTrigger? = { _ in nil }) {
        self.index = index
        self.substitution = substitution
    }

    public var snapshot: RuleSnapshot<Action> {
        get { index.snapshot }
        set { index = RuleSnapshot.Index(newValue) }
    }

    public var tracksMovement: Bool { index.tracksMovement || active.values.contains { !$0.ended && $0.press.directsMotion } || waiting.values.contains { $0.fallback?.directsMotion == true } }

    public var nextDeadline: Duration? { chain([pending.first?.event.timestamp, combinations.deadlines.min()], active.values.lazy.map(\.press.deadline)).compacted().min() }

    public func binding(for event: NormalizedInput, in context: InputContext) -> InputBinding<Action>? {
        let source = InputSource(event)
        switch event.edge {
        case .up, .cancel:
            var preview = combinations
            preview.expire(at: event.timestamp)
            preview.release(source, cancelled: event.edge == .cancel)
            let ready = preview.resolve().first { $0.members.contains(source) }
            let held = active.values.first { $0.owns(source, on: event.edge) }
            return held?.press.row ?? ready?.press.row ?? (event.edge == .up ? waiting[source]?.fallback?.row : nil)
        case .down where physical[source] != nil: return owner(of: source, on: event.edge)?.value.press.row ?? waiting[source]?.fallback?.row
        case .change:
            switch owner(of: source, on: event.edge) {
            case let owner?: return owner.value.press.row
            case nil where physical[source] != nil: return waiting[source]?.fallback?.row
            case nil where !event.hasMotion: return nil
            case nil: break
            }
        case .down, .pulse: break
        }
        let (choice, fallback, immediate) = selection(for: event, in: context)
        switch fallback {
        case let press? where event.edge == .down && followsRelease(press, within: \.debounce): return nil
        case _ where choice.combines:
            var preview = combinations
            preview.expire(at: event.timestamp)
            preview.receive(choice, immediate: immediate)
            let selected = preview.resolve().first { $0.members.contains(source) }?.press ?? fallback
            return selected.flatMap { event.edge == .down && followsRelease($0, within: \.debounce) ? nil : $0.row }
        default: return fallback?.row
        }
    }

    private func owner(of source: InputSource, on edge: InputEdge) -> (key: UInt64, value: Active)? { active.elements.last { $0.value.owns(source, on: edge) } }

    private func selection(for event: NormalizedInput, in context: InputContext) -> (Combinations<Action>.Selection, InputPress<Action>?, Bool) {
        let choice = Combinations<Action>.Selection(event, in: context, index: index, substitution: substitution)
        let fallback = choice.candidate.map(choice.press)
        let immediate = fallback.map { press in event.edge == .down && (isDouble(press) || press.outputs.contains { $0.phase == .pressed && !$0.lazy }) } ?? false
        return (choice, fallback, immediate)
    }

    // --- [INPUT] -----------------------------------------------------------------------

    public mutating func process(_ event: NormalizedInput, in context: InputContext) -> (prior: [InputDecision<Action>], decision: InputDecision<Action>) {
        let decision = input(event, in: context)
        return (exchange(&pending, with: []), decision)
    }

    public mutating func input(_ event: NormalizedInput, in context: InputContext) -> InputDecision<Action> {
        let source = InputSource(event)
        switch event.edge {
        case .cancel:
            let decision = finish(event, source: source)
            update(through: event.timestamp)
            return decision
        case .up:
            update(through: event.timestamp, releasing: source)
            return finish(event, source: source)
        case .down, .change, .pulse: update(through: event.timestamp)
        }
        switch (event.edge, physical[source]) {
        case (.down, let original?):
            return owner(of: source, on: event.edge).flatMap { active[$0.key]?.press.repeatInput(event) }
                ?? InputDecision(event: event, target: .focused, route: original.route, emissions: [], opening: original.event, interruptsPress: false)
        case (.change, _):
            switch move(event, source: source) {
            case (let owner, let decision)? where decision.interruptsPress:
                interrupt(at: event.timestamp, excluding: owner)
                return decision
            case (_, let decision)?: return decision
            case nil where !event.hasMotion || event.trigger == .movement && !index.tracksMovement: return InputDecision(event: event, target: .focused, route: .pass, emissions: [])
            case nil: break
            }
        default: break
        }

        let (choice, fallback, immediate) = selection(for: event, in: context)
        switch fallback {
        case let press? where event.edge == .down && followsRelease(press, within: \.debounce):
            physical[source] = (event, .consume)
            return InputDecision(event: event, target: press.row.target, route: .consume, emissions: [], isTerminal: true)
        default: break
        }
        let combines = choice.combines
        let match = combines ? receive(choice, immediate: immediate) : nil

        let selected = match?.press ?? fallback
        switch selected {
        case let press? where match != nil && event.edge == .down && followsRelease(press, within: \.debounce):
            physical[source] = (event, .consume)
            combinations.release(source, cancelled: true)
            let resolved = settle()
            pending.append(contentsOf: resolved.prior)
            return InputDecision(event: event, target: press.row.target, route: .consume, emissions: [], isTerminal: true)
        case _ where event.interruptsPress && selected?.row.disposition != .consume:
            switch event.edge {
            case .change where !combines: interrupt(at: event.timestamp, excluding: nil)
            default: interruptActive(at: event.timestamp, current: source)
            }
        default: break
        }

        let decision: InputDecision<Action>
        switch event.edge {
        case .down where match == nil && combinations.contains(source) && !immediate:
            waiting[source] = Pending(event: event, fallback: fallback)
            decision = InputDecision(event: event, target: .focused, route: .deferInput, emissions: [], interruptsPress: choice.interrupts)
        default: decision = selected.map { begin($0, members: match?.members) } ?? InputDecision(event: event, target: .focused, route: .pass, emissions: [])
        }
        switch event.edge {
        case .down: physical[source] = (event, decision.route)
        case .change where !event.interruptsPress && decision.interruptsPress:
            let owner = active[ordinal]?.press.event == event ? ordinal : nil
            interruptActive(at: event.timestamp, current: source, excluding: owner)
        default: break
        }
        return decision
    }

    private mutating func move(_ event: NormalizedInput, source: InputSource) -> (UInt64?, InputDecision<Action>)? {
        let deferred = waiting.elements.last { key, item in item.fallback?.directsMotion == true && (source == key || event.trigger == .movement && source.follows(key)) }
        switch deferred {
        case let item? where !event.hasMotion || waiting[item.key]?.fallback?.accumulate(event) == false:
            return (nil, InputDecision(event: event, target: .focused, route: .deferInput, emissions: [], opening: item.value.event))
        case let item?:
            combinations.release(item.key, cancelled: false)
            let resolved = settle()
            pending.append(contentsOf: resolved.prior)
            fire(through: event.timestamp)
        case nil: break
        }
        switch owner(of: source, on: event.edge) {
        case let item?: return (active[item.key]?.press.move(event)).map { (item.key, $0) }
        case nil:
            return physical[source].map { original in
                let decision = InputDecision<Action>(event: event, target: .focused, route: original.route, emissions: [], opening: original.event)
                return (nil, decision)
            }
        }
    }

    private func followsRelease(_ press: InputPress<Action>, within interval: KeyPath<InputTiming, Duration>) -> Bool {
        released[Control(press)].map { release in (release.time..<release.time.deadline(after: press.timing[keyPath: interval])).contains(press.event.timestamp) } == true
    }

    private func isDouble(_ press: InputPress<Action>) -> Bool { press.outputs.contains { $0.phase == .doublePress } && followsRelease(press, within: \.doublePress) }

    private mutating func begin(_ initial: InputPress<Action>, members: [InputSource]? = nil) -> InputDecision<Action> {
        var press = initial
        let result: InputDecision<Action>
        switch press.event.edge {
        case .down:
            let double = isDouble(press)
            released[Control(press)] = nil
            result = press.begin(double: double)
        case .pulse where press.directsMotion, .change where press.directsMotion:
            let control = Control(press)
            press.step = steps[control]?.step ?? DirectionalStep()
            result = press.move(press.event)
            let time = press.event.timestamp
            let until = time.deadline(after: press.timing.stepPause)
            steps[control] = until > time ? (press.step, until) : nil
            expires = until > time ? min(expires ?? until, until) : expires
        default: result = press.begin(double: false)
        }
        switch Active(press: press, members: press.event.edge == .down ? members : []).retained {
        case let current?:
            ordinal &+= 1
            active[ordinal] = current
        case nil: break
        }
        return result
    }

    // --- [COMBINATIONS] ----------------------------------------------------------------

    private mutating func receive(_ selection: Combinations<Action>.Selection, immediate: Bool) -> Combinations<Action>.Match? {
        combinations.receive(selection, immediate: immediate)
        let resolved = settle(current: InputSource(selection.event))
        pending.append(contentsOf: resolved.prior)
        return resolved.winner
    }

    private mutating func resume(_ press: InputPress<Action>, members: [InputSource]? = nil, interrupted: Duration?) -> [InputDecision<Action>] {
        let result = begin(press, members: members)
        let route: InputRouteDecision = result.route == .pass ? .replay : result.route
        let opening = press.result(press.event, result.emissions, routing: route, isTerminal: result.isTerminal)
        switch interrupted {
        case let time?:
            let key = ordinal
            let due = active[key]?.advance(to: time) ?? []
            let interruption = active[key]?.press.interrupt(at: time)
            return [opening] + due + (interruption.map { [$0] } ?? [])
        case nil: return [opening]
        }
    }

    private mutating func settle(current: InputSource? = nil, releasing: InputSource? = nil) -> (winner: Combinations<Action>.Match?, prior: [InputDecision<Action>]) {
        let ready = combinations.resolve()
        let winner = current.flatMap { source in ready.first { $0.members.contains(source) } }
        let deferred = waiting.keys.filter { source in !combinations.contains(source) && (source != releasing || ready.contains { $0.members.contains(source) }) }
        let settlements = deferred.flatMap { source -> [InputDecision<Action>] in
            switch waiting.removeValue(forKey: source) {
            case let item?:
                let match = ready.first { $0.members.contains(source) }
                let pass = (match?.press.route ?? item.fallback?.route ?? .pass) == .pass
                physical[source]?.route = pass ? .pass : .consume
                switch (match, item.fallback) {
                case (nil, let fallback?):
                    let decisions = resume(fallback, interrupted: item.interrupted)
                    physical[source]?.route = pass ? .pass : decisions.last?.route ?? .consume
                    return decisions
                case (let winner?, _) where InputSource(winner.press.event) == source: return []
                default: return [InputDecision(event: item.event, target: .focused, route: pass ? .replay : .consume, emissions: [], isTerminal: true, interruptsPress: false)]
                }
            case nil: return []
            }
        }
        let openings = ready.flatMap { match -> [InputDecision<Action>] in
            switch current {
            case let source? where match.members.contains(source): return []
            default: return resume(match.press, members: match.members, interrupted: match.interrupted)
            }
        }
        return (winner, settlements + openings)
    }

    private mutating func finish(_ event: NormalizedInput, source: InputSource) -> InputDecision<Action> {
        combinations.release(source, cancelled: event.edge == .cancel)
        let resolution = settle(releasing: source)
        pending.append(contentsOf: resolution.prior)
        let original = physical.removeValue(forKey: source)
        let deferred = waiting.removeValue(forKey: source)
        switch (event.edge, deferred?.fallback) {
        case (.up, let press?) where press.route != .pass:
            let decisions = resume(press, interrupted: deferred?.interrupted)
            pending.append(contentsOf: decisions)
            fire(through: event.timestamp)
        case (.up, _) where !resolution.prior.isEmpty: fire(through: event.timestamp)
        default: break
        }

        let owners = active.elements.reversed().compactMap { $0.value.owns(source, on: event.edge) ? $0.key : nil }
        let decisions = owners.compactMap { key -> InputDecision<Action>? in
            active[key].map { item in
                var current = item
                let result = current.release(event)
                active[key] = current.retained
                switch result.event.edge {
                case .up where current.ended: remember(current.press, releasedAt: event.timestamp)
                default: break
                }
                return result
            }
        }
        pending.append(contentsOf: decisions.dropLast())
        switch (decisions.last, deferred?.fallback) {
        case (let result?, _): return result
        case (nil, let press?) where event.edge == .up:
            remember(press, releasedAt: event.timestamp)
            return press.result(event, [], routing: .replay, isTerminal: true)
        default:
            let route: InputRouteDecision =
                switch (deferred, event.edge) {
                case (.some, .up): .replay
                case (.some, .cancel): .consume
                default: original?.route ?? .pass
                }
            return InputDecision(event: event, target: .focused, route: route, emissions: [], opening: original?.event)
        }
    }

    private mutating func remember(_ press: InputPress<Action>, releasedAt time: Duration) {
        let double = press.outputs.contains { $0.phase == .doublePress } ? press.timing.doublePress : .zero
        let until = time.deadline(after: max(press.timing.debounce, double))
        released[Control(press)] = until > time ? (time, until) : nil
        expires = until > time ? min(expires ?? until, until) : expires
    }

    // --- [TIME_AND_RELEASE] ------------------------------------------------------------

    public mutating func interrupt(at time: Duration) {
        update(through: time)
        interrupt(at: time, excluding: nil)
    }

    private mutating func interrupt(at time: Duration, excluding owner: UInt64?) {
        combinations.interrupt(at: time)
        let resolution = settle()
        pending.append(contentsOf: resolution.prior)
        interruptActive(at: time, excluding: owner)
    }

    private mutating func interruptActive(at time: Duration, current: InputSource? = nil, excluding owner: UInt64? = nil) {
        fire(through: time)
        combinations.markInterruption(at: time, excluding: current)
        waiting = waiting.mapValues { item in
            var next = item
            next.interrupted = item.interrupted ?? (time >= item.event.timestamp ? time : nil)
            return next
        }
        let keys = active.elements.compactMap { key, item in item.press.interrupted || key == owner ? nil : key }
        let results = keys.compactMap { key -> InputDecision<Action>? in
            let result = active[key]?.press.interrupt(at: time)
            active[key] = active[key]?.retained
            return result
        }
        pending.append(contentsOf: results)
    }

    public mutating func advance(to time: Duration) -> [InputDecision<Action>] {
        update(through: time)
        return exchange(&pending, with: [])
    }

    private mutating func update(through time: Duration, releasing: InputSource? = nil) {
        switch expires {
        case let earliest? where earliest <= time:
            released = released.filter { $0.value.until > time }
            steps = steps.filter { $0.value.until > time }
            expires = chain(released.values.lazy.map(\.until), steps.values.lazy.map(\.until)).min()
        default: break
        }
        let expirations = combinations.deadlines.lazy.filter { $0 <= time }.uniqued().sorted().flatMap { deadline in
            combinations.expire(at: deadline)
            return settle(releasing: releasing).prior.map { (deadline, $0) }
        }
        fire(through: time, resolutions: expirations)
    }

    private mutating func fire(through time: Duration, resolutions: [(Duration, InputDecision<Action>)] = []) {
        let due = active.elements.compactMap { key, value in value.press.deadline.flatMap { $0 <= time ? key : nil } }
        switch due.first {
        case nil:
            pending.append(contentsOf: resolutions.lazy.map(\.1))
            return
        case .some: break
        }
        let results = due.flatMap { key -> [InputDecision<Action>] in
            let decisions = active[key]?.advance(to: time) ?? []
            active[key] = active[key]?.retained
            return decisions
        }
        let timed = results.lazy.map { decision in
            let ready = resolutions.first { _, opening in opening.row == decision.row && opening.opening == decision.opening }
            return (max(ready?.0 ?? decision.event.timestamp, decision.event.timestamp), decision)
        }
        func arrival(_ decision: InputDecision<Action>) -> (Duration, Int) {
            let event = decision.opening
            return (event.timestamp, physical.index(forKey: InputSource(event)) ?? .max)
        }
        let ordered = chain(resolutions, timed).sorted { first, second in first.0 == second.0 ? arrival(first.1) < arrival(second.1) : first.0 < second.0 }
        pending.append(contentsOf: ordered.lazy.map(\.1))
    }

    public mutating func cancel(device: UUID? = nil) -> [InputDecision<Action>] {
        func applies(_ source: InputSource) -> Bool { device == nil || source.device == device }
        combinations.cancel(device: device)
        steps = steps.filter { device != nil && $0.key.device != device }
        released = released.filter { device != nil && $0.key.device != device }
        let owners = active.elements.reversed().compactMap { key, item -> (UInt64, NormalizedInput)? in
            let event = item.press.event
            let member = item.members?.first(where: applies)
            return applies(InputSource(event)) || member != nil ? (key, member.flatMap { physical[$0]?.event } ?? event) : nil
        }
        let cancelled = owners.compactMap { key, opening -> InputDecision<Action>? in
            active.removeValue(forKey: key).flatMap { item in
                var press = item.press
                var event = opening
                event.edge = .cancel
                return item.ended ? nil : press.end(event)
            }
        }
        let ended = Set(cancelled.lazy.map { InputSource($0.event) })
        let affected = physical.keys.reversed().filter(applies)
        let remaining = affected.compactMap { source -> InputDecision<Action>? in
            waiting[source] = nil
            return physical.removeValue(forKey: source).flatMap { item in
                var event = item.event
                event.edge = .cancel
                return ended.contains(source) ? nil : InputDecision(event: event, target: .focused, route: .consume, emissions: [], opening: item.event)
            }
        }
        return exchange(&pending, with: []) + cancelled + remaining + settle().prior
    }
}
