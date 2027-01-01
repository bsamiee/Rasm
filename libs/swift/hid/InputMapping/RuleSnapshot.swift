internal import Algorithms
internal import CoreGraphics
internal import Keyboard
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct RuleSnapshot<Action: Codable & Hashable & Sendable>: Codable, Hashable, Sendable {
    public var rules: [InputRule<Action>]
    public var timing: InputTiming

    public func map<Other>(_ transform: (InputOutput<Action>) -> Other) -> RuleSnapshot<Other> {
        let groups = rules.map { group in
            let rows = group.rows.map { row in
                let outputs = row.outputs.map { $0.replacingAction(with: transform($0)) }
                return InputBinding(
                    id: row.id, trigger: row.trigger, enabled: row.enabled, stage: row.stage, required: row.required, allowed: row.allowed, condition: row.condition, disposition: row.disposition,
                    target: row.target, timing: row.timing, outputs: outputs, chordOptions: row.chordOptions)
            }
            return InputRule(id: group.id, name: group.name, enabled: group.enabled, condition: group.condition, rows: rows)
        }
        return RuleSnapshot<Other>(rules: groups, timing: timing)
    }

    public struct Index: Sendable {
        final class Candidate: Hashable, Sendable {
            let row: InputBinding<Action>
            let timing: InputTiming
            private let outputs: [InputOutput<Action>]
            private let priority: (stage: Int, modifiers: Int, index: Int)
            private let condition: InputCondition
            private let templates: [Int: Stroke]
            private let unconditional: Bool

            var tracksStrokes: Bool { !templates.isEmpty }

            init?(index: Int, condition: InputCondition, row: InputBinding<Action>, timing: InputTiming) {
                let members = row.trigger.members ?? [row.trigger]
                let paths = members.indexed().compactMap { offset, step -> (Int, [SIMD2<Double>])? in
                    switch step {
                    case .stroke(let path): (offset, path)
                    default: nil
                    }
                }
                let templates = Dictionary(uniqueKeysWithValues: paths).compactMapValues(Stroke.init)
                let required = row.required
                let outputs = row.disposition == .run ? row.outputs : []
                switch (InputStage.allCases.firstIndex(of: row.stage), required.match(required: required, allowing: nil)) {
                case (let stage?, let match?) where templates.count == paths.count && (row.disposition != .run || !outputs.isEmpty):
                    priority = (stage, -match.requiredCount, index)
                    self.condition = condition
                    self.row = row
                    self.timing = row.timing ?? timing
                    self.templates = templates
                    let unconditional = outputs.allSatisfy { $0.condition == .all([]) }
                    self.unconditional = unconditional
                    self.outputs = unconditional ? Self.phaseLists(outputs) : outputs
                default: return nil
                }
            }

            static func == (lhs: Candidate, rhs: Candidate) -> Bool { lhs === rhs }

            func hash(into hasher: inout Hasher) { hasher.combine(ObjectIdentifier(self)) }

            func precedes(_ other: Candidate) -> Bool { priority < other.priority }

            func accepts(_ sample: InputTrigger.Sample, completing: Bool = true) -> Bool {
                let context = sample.context
                return sample.flags.match(required: row.required, allowing: row.allowed) != nil && condition.matches(context) && row.condition.matches(context)
                    && hasOutcome(for: sample, completing: completing)
            }

            private func hasOutcome(for sample: InputTrigger.Sample, completing: Bool) -> Bool {
                switch row.disposition {
                case .pass, .consume: true
                case .run where completing && sample.edge != .down:
                    outputs(in: sample.context).contains { output in
                        switch output.phase {
                        case .pressed: !output.lazy
                        case .delayed: true
                        default: sample.hasMotion && output.phase.directsMotion
                        }
                    }
                case .run: unconditional || outputs.contains { $0.condition.matches(sample.context) }
                }
            }

            func outputs(in context: InputContext) -> [InputOutput<Action>] { unconditional ? outputs : Self.phaseLists(outputs.filter { $0.condition.matches(context) }) }

            private static func phaseLists(_ eligible: [InputOutput<Action>]) -> [InputOutput<Action>] {
                let halts = eligible.enumerated().lazy.filter { $0.element.halt }.map { ($0.element.phase, $0.offset) }
                let last = Dictionary(halts, uniquingKeysWith: { first, _ in first })
                return last.isEmpty ? eligible : eligible.enumerated().compactMap { index, output in index <= (last[output.phase] ?? index) ? output : nil }
            }

            func matches(_ sample: InputTrigger.Sample, at offset: Int) -> Bool {
                switch (sample.trigger, row.trigger) {
                case (.stroke, _):
                    switch (templates[offset], sample.stroke) {
                    case (let recorded?, let path?): recorded.matches(path, tolerance: timing.strokeTolerance ?? timing.dragDistance)
                    default: false
                    }
                case (_, .chord(let members)), (_, .sequence(let members)): members[offset].matches(sample.trigger)
                default: row.trigger.matches(sample.trigger)
                }
            }
        }

        private struct Lookup: Sendable {
            private let buckets: [InputTrigger: [Candidate]]
            private let strokes: [Candidate]

            var isEmpty: Bool { buckets.isEmpty && strokes.isEmpty }

            init(_ candidates: [Candidate], keys: (InputTrigger) -> [InputTrigger]) {
                let pairs = candidates.flatMap { candidate in keys(candidate.row.trigger).map { ($0, candidate) } }
                let (inputs, paths) = pairs.partitioned { trigger, _ in
                    switch trigger {
                    case .stroke: true
                    default: false
                    }
                }
                strokes = Array(paths.lazy.map(\.1).uniqued())
                buckets = Dictionary(grouping: inputs, by: \.0).mapValues { $0.map(\.1) }
            }

            func first(_ sample: InputTrigger.Sample) -> Candidate? {
                switch sample.trigger {
                case .stroke: return strokes.first { $0.accepts(sample) && $0.matches(sample, at: 0) }
                default:
                    let exact = buckets[sample.trigger]?.first { $0.accepts(sample) }
                    let broad = sample.trigger.wildcard.flatMap { buckets[$0] }
                    return broad?.lazy.prefix { candidate in exact.map(candidate.precedes) ?? true }.first { $0.accepts(sample) } ?? exact
                }
            }

            subscript(trigger: InputTrigger) -> [Candidate] {
                switch trigger {
                case .stroke: return strokes
                default:
                    let exact = buckets[trigger]
                    let broad = trigger.wildcard.flatMap { buckets[$0] }
                    switch (exact, broad) {
                    case (let specific?, let general?): return Array(chain(specific, general).uniqued())
                    default: return exact ?? broad ?? []
                    }
                }
            }
        }

        public let snapshot: RuleSnapshot<Action>
        public let tracksStrokes: Bool
        let tracksMovement: Bool
        let changes: Set<InputTrigger>
        private let byStage: [InputStage: Lookup]
        private let members: Lookup
        private let starts: Lookup

        public init(_ snapshot: RuleSnapshot<Action>) {
            self.snapshot = snapshot
            let entries = snapshot.rules.lazy.filter(\.enabled).flatMap { group in group.rows.lazy.filter(\.enabled).map { (group.condition, $0) } }
            let enabled: [Candidate] = entries.enumerated().compactMap { index, entry -> Candidate? in Candidate(index: index, condition: entry.0, row: entry.1, timing: snapshot.timing) }
            let candidates = enabled.sorted { first, second in first.precedes(second) }
            tracksStrokes = candidates.contains(where: \.tracksStrokes)
            let participants = candidates.lazy.compactMap(\.row.trigger.members).joined()
            changes = Set(
                participants.filter { trigger in
                    switch trigger {
                    case .movement, .axis, .gesture, .wheel, .control: true
                    default: false
                    }
                })
            tracksMovement = changes.contains(.movement) || candidates.contains { $0.row.trigger == .movement }
            byStage = Dictionary(grouping: candidates, by: \.row.stage).mapValues { rows in Lookup(rows) { [$0] } }
            members = Lookup(candidates) { trigger in
                switch trigger {
                case .chord(let keys) where keys.count > 1: Array(keys.uniqued())
                default: []
                }
            }
            starts = Lookup(candidates) { trigger in
                switch trigger {
                case .sequence(let steps) where steps.count > 1: Array(steps.prefix(1))
                default: []
                }
            }
        }

        var hasCombinations: Bool { !members.isEmpty || !starts.isEmpty }

        func match(_ sample: InputTrigger.Sample, stage: InputStage) -> Candidate? { byStage[stage]?.first(sample) }

        func resolve(_ sample: InputTrigger.Sample) -> Candidate? { match(sample, stage: .rule) ?? match(sample, stage: .function) }

        func chords(containing trigger: InputTrigger) -> [Candidate] { members[trigger] }

        func sequences(startingWith trigger: InputTrigger) -> [Candidate] { starts[trigger] }
    }
}
