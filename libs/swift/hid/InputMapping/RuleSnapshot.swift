internal import Algorithms
internal import CasePaths
internal import CoreGraphics
public import Encoding
public import Foundation
internal import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RuleSnapshot<Action: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    @Init @KeepingUnknown public var rules: [MappingRule<Action>]
    @Init @JSONDocument public var timing: BindingTiming

    public var bindings: some Sequence<TriggerBinding<Action>> { rules.lazy.flatMap(\.bindings) }

    public func activeBindings(in context: RuleContext? = nil) -> [(condition: RuleCondition, binding: TriggerBinding<Action>)] {
        func accepts(_ condition: RuleCondition) -> Bool { context.map(condition.matches) ?? true }
        return rules.filter { $0.enabled && accepts($0.condition) }.flatMap { rule in rule.bindings.lazy.filter { $0.enabled && accepts($0.condition) }.map { (rule.condition, $0) } }
    }

    public subscript(rule id: UUID) -> MappingRule<Action>? {
        get { rules.first { $0.id == id } }
        set {
            let index = rules.firstIndex { $0.id == id } ?? rules.endIndex
            rules.replaceSubrange(index..<min(index + 1, rules.endIndex), with: newValue.map { [$0] } ?? [])
        }
    }

    public subscript(binding id: UUID) -> TriggerBinding<Action>? {
        get { bindings.first { $0.id == id } }
        set { rules = rules.map { rule in rule.withBindings(rule.bindings.flatMap { binding in binding.id == id ? newValue.map { [$0] } ?? [] : [binding] }) } }
    }

    public mutating func insert(_ binding: TriggerBinding<Action>, into rule: UUID? = nil) throws(InputMappingError) {
        switch (rule, rule.flatMap { id in rules.firstIndex { $0.id == id } }) {
        case (_, let index?): rules[index].bindings.append(binding)
        case (nil, nil): rules.append(MappingRule(bindings: [binding]))
        case (let id?, nil): throw .missingRule(id)
        }
    }

    public mutating func insert(_ binding: TriggerBinding<Action>, under condition: RuleCondition, named name: String = "") {
        let index = rules.firstIndex { $0.enabled && $0.condition == condition } ?? rules.endIndex
        let rule = rules[index...].first ?? MappingRule(name: name, condition: condition)
        rules.replaceSubrange(index..<min(index + 1, rules.endIndex), with: [rule.withBindings(rule.bindings + [binding])])
    }

    public mutating func move(_ binding: UUID, before other: UUID?, in rule: UUID) {
        let moved = self[rule: rule].flatMap { _ in self[binding: binding] }
        rules =
            moved.map { moving in
                rules.map { group in
                    let rest = group.bindings.filter { $0.id != binding }
                    let position = other.flatMap { id in rest.firstIndex { $0.id == id } } ?? rest.endIndex
                    return group.withBindings(group.id == rule ? Array(rest[..<position] + [moving] + rest[position...]) : rest)
                }
            } ?? rules
    }

    public func map<Other>(_ transform: (TriggerBinding<Action>.Output) -> Other) -> RuleSnapshot<Other> {
        let groups = rules.map { rule in rule.replacingBindings(rule.bindings.map { binding in binding.replacingOutputs(binding.outputs.map { $0.replacingAction(with: transform($0)) }) }) }
        return RuleSnapshot<Other>(rules: groups, timing: timing)
    }

    public mutating func replaceDevice(_ prior: UUID, with id: UUID, action: (Action) -> Action) {
        rules = rules.map { rule in
            var next = rule
            next.condition = rule.condition.replacingDevice(prior, with: id)
            next.bindings = rule.bindings.map { binding in
                var row = binding
                row.condition = binding.condition.replacingDevice(prior, with: id)
                row.outputs = binding.outputs.map { output in
                    var step = output
                    (step.condition, step.action) = (output.condition.replacingDevice(prior, with: id), action(output.action))
                    return step
                }
                return row
            }
            return next
        }
    }

    struct Program: Sendable {
        let snapshot: RuleSnapshot<Action>
        let stages: [Index]

        init(_ snapshot: RuleSnapshot<Action>, projection: @escaping @Sendable (Action) -> ActionProjection) {
            self.snapshot = snapshot
            let entries = snapshot.activeBindings()
            stages = MappingStage.allCases.map { stage in
                Index(
                    entries.filter { $0.binding.stage == stage }.enumerated().compactMap { index, entry in
                        Index.Candidate(index: index, condition: entry.condition, binding: entry.binding, timing: entry.binding[timing: snapshot.timing], projection: projection)
                    })
            }
        }
    }

    struct Index: Sendable {
        final class Candidate: Hashable, Sendable {
            let binding: TriggerBinding<Action>
            let timing: BindingTiming
            let outputs: [TriggerBinding<Action>.Output]
            let projection: @Sendable (Action) -> ActionProjection
            let pattern: EventPattern
            private let order: (scope: Int, index: Int)
            private let condition: RuleCondition
            private let templates: [Int: PointerPath]

            var tracksStrokes: Bool { !templates.isEmpty }
            var hasLazyOutputs: Bool { outputs.contains { $0.lazy && $0.phase == .pressed } }

            init?(index: Int, condition: RuleCondition, binding: TriggerBinding<Action>, timing: BindingTiming, projection: @escaping @Sendable (Action) -> ActionProjection) {
                let members = binding.trigger.members ?? [binding.trigger]
                let paths = members.indexed().compactMap { offset, step in step[case: \.stroke].map { path in (offset, path) } }
                let outputs = binding.disposition == .run ? binding.outputs : []
                let scoped = binding.stage != .complexModifications && [condition, binding.condition].contains { scope in scope.leaves.contains { $0.is(\.device) || $0.is(\.deviceMatching) } }
                switch Dictionary(uniqueKeysWithValues: paths).compactMapValues(PointerPath.init) {
                case let templates where templates.count == paths.count && (binding.disposition != .run || !outputs.isEmpty):
                    (self.condition, self.binding, self.timing, self.projection) = (condition, binding, timing, projection)
                    (self.templates, self.outputs, order, pattern) = (templates, outputs, (scoped ? 0 : 1, index), binding.pattern)
                default: return nil
                }
            }

            static func == (lhs: Candidate, rhs: Candidate) -> Bool { lhs === rhs }

            func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

            func precedes(_ other: Candidate) -> Bool { order < other.order }

            func accepts(_ sample: Trigger.Sample, completing: Bool = true) -> Bool {
                let context = sample.context
                return (binding.integerValue ?? sample.integerValue) == sample.integerValue && pattern.match(sample.flags) != nil && condition.matches(context) && binding.condition.matches(context)
                    && hasOutcome(for: sample, completing: completing)
            }

            private func hasOutcome(for sample: Trigger.Sample, completing: Bool) -> Bool {
                binding.disposition != .run || !completing || sample.edge == .down
                    || outputs.contains { output in
                        let answers =
                            switch output.phase {
                            case .pressed: !output.lazy
                            case .delayed: true
                            case .released, .alone, .held, .doublePress, .cancelled, .followedBy, .otherKey, .allReleased, .left, .right, .up, .down, .changed:
                                sample.hasMotion && output.phase.directsMotion
                            }
                        return answers && output.condition.matches(sample.context)
                    }
            }

            func matches(_ sample: Trigger.Sample, at offset: Int) -> Bool {
                sample.trigger.isStroke
                    ? sample.stroke.flatMap { path in templates[offset]?.matches(path, tolerance: timing.strokeTolerance ?? timing.dragDistance) } == true
                    : (binding.trigger.members?[offset] ?? binding.trigger).matches(sample.trigger)
            }
        }

        private struct Lookup: Sendable {
            private let buckets: [Trigger: [Candidate]]
            private let strokes: [Candidate]

            var isEmpty: Bool { buckets.isEmpty && strokes.isEmpty }

            init(_ candidates: [Candidate], keys: (Trigger) -> [Trigger]) {
                let pairs = candidates.flatMap { candidate in keys(candidate.binding.trigger).map { ($0, candidate) } }
                let (inputs, paths) = pairs.partitioned(by: \.0.isStroke)
                strokes = Array(paths.lazy.map(\.1).uniqued())
                buckets = Dictionary(grouping: inputs, by: \.0).mapValues { $0.map(\.1) }
            }

            func first(_ sample: Trigger.Sample) -> Candidate? {
                func accepted(under key: Trigger?) -> Candidate? { key.flatMap { trigger in buckets[trigger]?.first { candidate in candidate.accepts(sample) } } }
                func earlier(_ first: Candidate?, _ second: Candidate?) -> Candidate? {
                    switch (first, second) {
                    case (let first?, let second?): second.precedes(first) ? second : first
                    case (let only?, nil), (nil, let only?): only
                    case (nil, nil): nil
                    }
                }
                let trigger = sample.trigger
                return trigger.isStroke
                    ? strokes.first { candidate in candidate.accepts(sample) && candidate.matches(sample, at: 0) }
                    : earlier(earlier(accepted(under: trigger), accepted(under: trigger.pageWildcard)), accepted(under: trigger.wildcard))
            }

            subscript(trigger: Trigger) -> [Candidate] { trigger.isStroke ? strokes : Array([trigger, trigger.pageWildcard, trigger.wildcard].compacted().flatMap { buckets[$0] ?? [] }.uniqued()) }
        }

        let tracksStrokes: Bool
        let tracksMovement: Bool
        let changes: Set<Trigger>
        private let entries: Lookup
        private let members: Lookup
        private let starts: Lookup

        init(_ enabled: [Candidate] = []) {
            let candidates = enabled.sorted { first, second in first.precedes(second) }
            tracksStrokes = candidates.contains(where: \.tracksStrokes)
            let participants = candidates.lazy.compactMap(\.binding.trigger.members).joined()
            changes = Set(participants.filter(\.reportsChanges))
            tracksMovement = changes.contains(.movement) || candidates.contains { $0.binding.trigger == .movement }
            entries = Lookup(candidates) { [$0] }
            members = Lookup(candidates) { trigger in trigger[case: \.chord].map { $0.count > 1 ? Array($0.uniqued()) : [] } ?? [] }
            starts = Lookup(candidates) { trigger in trigger[case: \.sequence].map { $0.count > 1 ? Array($0.prefix(1)) : [] } ?? [] }
        }

        var hasCombinations: Bool { !members.isEmpty || !starts.isEmpty }

        func match(_ sample: Trigger.Sample) -> Candidate? { entries.first(sample) }

        func chords(containing trigger: Trigger) -> [Candidate] { members[trigger] }

        func sequences(startingWith trigger: Trigger) -> [Candidate] { starts[trigger] }
    }
}

@DomainError public enum InputMappingError: Hashable {
    case missingRule(UUID)
    case invalidExpression(RuleExpression.Fault)
    case expressionsUnavailable
    case invalidPattern(String)
}
