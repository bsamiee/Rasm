internal import Algorithms
internal import CoreGraphics
internal import Foundation
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

struct Pipeline<Action: Codable & Hashable & Sendable>: Sendable {
    private struct Stage: Sendable {
        var matcher: Matcher<Action>
        var modifiers: [PhysicalEvent.Source: CGEventFlags] = [:]
    }

    private struct Origin: Sendable {
        let id: UInt64
        let emission: InputRouter<Action>.Emission
        let decision: InputRouter<Action>.Decision

        var flags: CGEventFlags { emission.output.flags.union(emission.accompanying) }
    }

    private struct Entry: Sendable {
        let flags: CGEventFlags
        var isExact = false
        var origin: Origin?
        var ending: (id: UInt64, decision: InputRouter<Action>.Decision)?
    }

    private struct Step: Sendable {
        let id: UInt64
        let decision: InputRouter<Action>.Decision
        let isInput: Bool

        func attributed(to owner: InputRouter<Action>.Decision) -> Self {
            isInput && decision.bindingID == nil ? Self(id: id, decision: owner.answering(decision.event, routing: decision.route).selecting([]), isInput: true) : self
        }
    }

    private let projection: @Sendable (Action) -> ActionProjection
    private var stages: [Stage]
    private var entries: [PhysicalEvent.Source: Entry] = [:]
    private var ordinal: UInt64 = 0

    var program: RuleSnapshot<Action>.Program { didSet { zip(stages.indices, program.stages).forEach { stages[$0].matcher.index = $1 } } }

    init(_ snapshot: RuleSnapshot<Action>, projection: @escaping @Sendable (Action) -> ActionProjection = { _ in .effect }) {
        (program, self.projection) = (RuleSnapshot<Action>.Program(snapshot, projection: projection), projection)
        stages = program.stages.map { Stage(matcher: Matcher(index: $0)) }
    }

    var snapshot: RuleSnapshot<Action> { program.snapshot }
    var tracksStrokes: Bool { stages.contains { $0.matcher.index.tracksStrokes } }
    var tracksMovement: Bool { stages.contains(where: \.matcher.tracksMovement) }
    var nextDeadline: Duration? { stages.lazy.compactMap(\.matcher.nextDeadline).min() }
    var isIdle: Bool { stages.allSatisfy(\.matcher.isIdle) }

    func replacing(_ snapshot: RuleSnapshot<Action>) -> Self {
        var next = self
        next.program = RuleSnapshot<Action>.Program(snapshot, projection: projection)
        return next
    }

    func binding(for event: PhysicalEvent, in context: RuleContext) -> TriggerBinding<Action>? {
        var (preview, scope) = (self, context)
        let (_, decision, following) = preview.process(event, in: &scope)
        let source = PhysicalEvent.Source(event)
        return decision.bindingID.flatMap { snapshot[binding: $0] } ?? preview.stages.firstNonNil { $0.matcher.fallback(for: source) }
            ?? following.firstNonNil(\.bindingID).flatMap { snapshot[binding: $0] }
    }

    // --- [INPUT]

    mutating func process(
        _ event: PhysicalEvent, in context: inout RuleContext
    ) -> (prior: [InputRouter<Action>.Decision], decision: InputRouter<Action>.Decision, following: [InputRouter<Action>.Decision]) {
        let source = PhysicalEvent.Source(event)
        let due = drain(in: &context) { $0 < event.timestamp }
        entries[source] = event.edge == .down ? Entry(flags: event.modifiers) : entries[source]
        let steps = joined(due + run(event, at: 0, isReplayed: false, in: &context))
        let answer = steps.lastIndex { $0.isInput && PhysicalEvent.Source($0.decision.event) == source && $0.decision.event.edge == event.edge }
        func settled(_ range: some Sequence<Step>) -> [InputRouter<Action>.Decision] { range.filter { !$0.isInput || $0.decision.route != .deferInput }.map(\.decision) }
        return (
            settled(steps[..<(answer ?? steps.endIndex)]), answer.map { steps[$0].decision } ?? InputRouter<Action>.Decision(event: event, target: .focused, route: .consume, emissions: []),
            settled(steps[(answer ?? steps.endIndex)...].dropFirst())
        )
    }

    mutating func advance(to time: Duration, in context: inout RuleContext) -> [InputRouter<Action>.Decision] { joined(drain(in: &context) { $0 <= time }).map(\.decision) }

    mutating func interrupt(at time: Duration, in context: inout RuleContext) -> [InputRouter<Action>.Decision] {
        let due = drain(in: &context) { $0 <= time }
        let steps = stages.indices.flatMap { stage in stages[stage].matcher.interrupt(at: time, in: &context).flatMap { settle($0, at: stage, isReplayed: false, in: &context) } }
        return joined(due + steps).map(\.decision)
    }

    mutating func cancel(device: UUID? = nil, in context: inout RuleContext) -> [InputRouter<Action>.Decision] {
        let steps = stages.indices.flatMap { stage -> [Step] in
            let resolved = stages[stage].matcher.cancel(device: device, in: &context)
            stages[stage].modifiers = stages[stage].modifiers.filter { device != nil && $0.key.device != device }
            return resolved.flatMap { settle($0, at: stage, isReplayed: false, in: &context) }
        }
        entries = entries.filter { device != nil && $0.key.device != device }
        return joined(steps).map(\.decision)
    }

    private mutating func drain(in context: inout RuleContext, through includes: (Duration) -> Bool) -> [Step] {
        var steps: [Step] = []
        while let (stage, time) = next(where: includes) {
            let resolved = stages[stage].matcher.advance(to: time, in: &context)
            steps.append(contentsOf: resolved.flatMap { settle($0, at: stage, isReplayed: false, in: &context) })
        }
        return steps
    }

    private func next(where includes: (Duration) -> Bool) -> (stage: Int, time: Duration)? {
        let waiting = stages.firstIndex(where: \.matcher.hasPending).map { (stage: $0, time: Duration.zero) }
        let timed = stages.indices.compactMap { index in stages[index].matcher.nextDeadline.map { (stage: index, time: $0) } }.min { $0.time < $1.time }
        return waiting ?? timed.flatMap { includes($0.time) ? $0 : nil }
    }

    // --- [STAGES]

    private mutating func run(_ event: PhysicalEvent, at stage: Int, isReplayed: Bool, in context: inout RuleContext) -> [Step] {
        var (input, scope) = (event, context)
        input.modifiers = flags(for: event, at: stage)
        scope.isChanged = event.press != nil || context.isChanged
        let steps = stages[stage].matcher.process(input, in: &scope)
        context.variables = scope.variables
        return steps.flatMap { step in
            let answers = step.isInput && step.decision.event == input
            return settle(answers ? Matcher<Action>.Step(decision: step.decision.answering(event), isInput: true) : step, at: stage, isReplayed: answers && isReplayed, in: &context)
        }
    }

    private func flags(for event: PhysicalEvent, at stage: Int) -> CGEventFlags {
        let entry = entries[PhysicalEvent.Source(event)]
        let base = entry?.flags ?? event.modifiers
        let held = entry?.isExact == true ? base : stages[stage].modifiers.values.reduce(into: base) { $0.formUnion($1) }
        let ready = entry?.isExact == true ? held : stages[...stage].reduce(into: held) { $0.formUnion($1.matcher.unposted) }
        return entry?.origin.map { ready.removing($0.decision.mandatory).union($0.flags) } ?? ready
    }

    private mutating func settle(_ step: Matcher<Action>.Step, at stage: Int, isReplayed: Bool, in context: inout RuleContext) -> [Step] {
        ordinal &+= 1
        let id = ordinal
        let source = PhysicalEvent.Source(step.decision.event)
        let parent = entries[source]?.origin
        let decision = parent.map { step.decision.suppressing($0.decision.mandatory) } ?? step.decision
        let event = decision.event
        let carried = parent?.flags.removing(step.decision.mandatory) ?? []
        let answers: [Step]
        switch (step.isInput, decision.route, event.edge) {
        case (false, _, _): answers = [Step(id: id, decision: decision.selecting([]), isInput: false)]
        case (true, .pass, _): answers = forward(event, past: stage, isReplayed: isReplayed, in: &context).map { $0.attributed(to: decision) }
        case (true, .replay, .up):
            let opening = forward(decision.start, past: stage, isReplayed: true, in: &context).filter { !$0.isInput || $0.decision.route != .replay }
            answers = opening + forward(event, past: stage, isReplayed: true, in: &context).map { $0.attributed(to: decision) }
        case (true, .replay, _): answers = forward(event, past: stage, isReplayed: true, in: &context).map { $0.attributed(to: decision) }
        case (true, .consume, _), (true, .deferInput, _):
            let ends = decision.route == .consume && (event.edge == .up || event.edge == .cancel)
            entries[source] = ends ? nil : entries[source]
            answers = [Step(id: id, decision: decision.selecting([]), isInput: event.press == nil)]
        }
        return answers + decision.emissions.flatMap { send($0.carrying(carried), of: decision, as: id, past: stage, in: &context) }
    }

    private mutating func send(_ emission: InputRouter<Action>.Emission, of decision: InputRouter<Action>.Decision, as id: UInt64, past stage: Int, in context: inout RuleContext) -> [Step] {
        let sent: (trigger: Trigger, flags: CGEventFlags)? =
            switch projection(emission.output.action) {
            case .event(let trigger, let flags): (trigger, flags)
            case .input: emission.trigger.map { ($0, []) }
            case .assignment, .effect: nil
            }
        switch sent {
        case nil: return [Step(id: id, decision: decision.selecting([emission]), isInput: false)]
        case (let trigger, let flags)?:
            var event = decision.event
            (event.trigger, event.press, event.delta, event.integerValue) = (trigger, emission.press, .zero, 1)
            let source = PhysicalEvent.Source(event)
            switch emission.edge {
            case .down, .pulse, .change:
                let base = emission.modifiers ?? entries[PhysicalEvent.Source(decision.event)]?.flags ?? decision.event.modifiers
                event.edge = .down
                entries[source] = Entry(flags: base, isExact: emission.modifiers != nil, origin: Origin(id: id, emission: emission.carrying(flags), decision: decision))
                let pressed = forward(event, past: stage, isReplayed: false, in: &context)
                event.edge = .up
                return emission.edge == .down ? pressed : pressed + forward(event, past: stage, isReplayed: false, in: &context)
            case .up, .cancel:
                event.edge = emission.edge
                entries[source]?.ending = (id, decision)
                return forward(event, past: stage, isReplayed: false, in: &context)
            }
        }
    }

    private mutating func forward(_ event: PhysicalEvent, past stage: Int, isReplayed: Bool, in context: inout RuleContext) -> [Step] {
        let source = PhysicalEvent.Source(event)
        let flags = event.trigger.usage.flatMap(Modifier.flags(for:)).map { $0.union(entries[source]?.origin?.flags ?? []) }
        stages[stage].modifiers[source] = event.edge == .down ? flags : event.edge == .change ? stages[stage].modifiers[source] : nil
        let next = stage + 1
        return next < stages.count ? run(event, at: next, isReplayed: isReplayed, in: &context) : deliver(event, isReplayed: isReplayed)
    }

    private mutating func deliver(_ event: PhysicalEvent, isReplayed: Bool) -> [Step] {
        let source = PhysicalEvent.Source(event)
        let ends = event.edge == .up || event.edge == .cancel
        let entry = ends ? entries.removeValue(forKey: source) : entries[source]
        switch (entry?.origin, event.press) {
        case (let origin?, _) where !ends: return [Step(id: origin.id, decision: origin.decision.selecting([origin.emission]), isInput: false)]
        case (let origin?, _) where origin.emission.edge == .down:
            let (id, decision) = entry?.ending ?? (origin.id, origin.decision)
            return [Step(id: id, decision: decision.selecting([origin.emission.ending(with: event.edge)]), isInput: false)]
        case (.some, _), (nil, .some): return []
        case (nil, nil):
            let route: PhysicalEvent.Route = event.edge == .cancel ? .consume : isReplayed ? .replay : .pass
            return [Step(id: 0, decision: InputRouter<Action>.Decision(event: event, target: .focused, route: route, emissions: []), isInput: true)]
        }
    }

    // --- [ORDER]

    private func joined(_ steps: [Step]) -> [Step] {
        let runs = steps.chunked { $0.id == $1.id && $0.id != 0 }
        let last = Dictionary(runs.enumerated().map { index, run in (run.first?.id ?? 0, index) }, uniquingKeysWith: max)
        return runs.enumerated().compactMap { index, run -> Step? in
            run.first.flatMap { head in
                let emissions = run.flatMap(\.decision.emissions)
                let isInput = run.contains(where: \.isInput)
                let isTerminal = head.decision.isTerminal && (head.id == 0 || last[head.id] == index)
                let isSilent = !isInput && emissions.isEmpty && !(isTerminal && head.decision.bindingID != nil)
                return isSilent ? nil : Step(id: head.id, decision: head.id == 0 ? head.decision : head.decision.selecting(emissions, isTerminal: isTerminal), isInput: isInput)
            }
        }
    }
}
