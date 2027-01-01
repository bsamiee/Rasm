internal import Algorithms
internal import CoreGraphics
internal import Foundation
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

struct Combinations<Action: Codable & Hashable & Sendable>: Sendable {
    struct Selection {
        let event: NormalizedInput
        let index: RuleSnapshot<Action>.Index
        let candidate: RuleSnapshot<Action>.Index.Candidate?
        private let first: RuleSnapshot<Action>.Index.Candidate?
        private let original: InputTrigger.Sample
        private let mapped: InputTrigger.Sample?
        private let substitution: @Sendable (Action) -> InputTrigger?

        init(_ event: NormalizedInput, in context: InputContext, index: RuleSnapshot<Action>.Index, substitution: @escaping @Sendable (Action) -> InputTrigger?) {
            let original = InputTrigger.Sample(event, in: context)
            let first = index.match(original, stage: .substitution)
            let mapped: InputTrigger.Sample? =
                switch first {
                case let candidate?: original.substituting(candidate, using: substitution)
                case nil: original
                }
            (self.event, self.index, self.substitution) = (event, index, substitution)
            (self.original, self.first, self.mapped) = (original, first, mapped)
            candidate = mapped.flatMap(index.resolve) ?? first
        }

        var interrupts: Bool { event.interruptsPress && candidate?.row.disposition != .consume }

        var combines: Bool {
            switch event.edge {
            case .down, .pulse: index.hasCombinations
            case .change: index.changes.contains(event.trigger) || mapped.map { $0.trigger != event.trigger && index.changes.contains($0.trigger) } == true
            case .up, .cancel: false
            }
        }

        func press(_ choice: RuleSnapshot<Action>.Index.Candidate) -> InputPress<Action> {
            switch choice.row.stage {
            case .substitution where choice !== first:
                let projected = original.substituting(choice, using: substitution)
                switch (projected, projected.flatMap(index.resolve)) {
                case (let input?, let target?): return InputPress(choice, event: event, context: input.context, target: target)
                default: return InputPress(choice, event: event, context: original.context)
                }
            case .substitution: return InputPress(choice, event: event, context: original.context)
            case .rule, .function: return InputPress(choice, event: event, context: mapped?.context ?? original.context)
            }
        }

        func starts(_ lookup: (InputTrigger) -> [RuleSnapshot<Action>.Index.Candidate]) -> [RuleSnapshot<Action>.Index.Candidate] {
            let raw = lookup(event.trigger)
            switch mapped?.trigger {
            case let trigger? where trigger != event.trigger: return raw.filter { $0.row.stage == .substitution } + lookup(trigger).filter { $0.row.stage != .substitution }
            default: return raw
            }
        }

        func input(for choice: RuleSnapshot<Action>.Index.Candidate, offset: Int) -> InputTrigger.Sample? {
            let sample = choice.row.stage == .substitution ? original : mapped
            let completing = choice.row.trigger.members?.count == offset + 1
            return sample.flatMap { choice.accepts($0, completing: completing) ? $0 : nil }
        }

        func prefers(_ choice: RuleSnapshot<Action>.Index.Candidate) -> Bool {
            switch (choice.row.stage, candidate) {
            case (.substitution, _): first.map(choice.precedes) ?? true
            case (_, let selected?) where selected.row.stage != .substitution: choice.precedes(selected)
            default: mapped != nil
            }
        }
    }

    struct Match: Sendable {
        let press: InputPress<Action>
        let members: [InputSource]
        var interrupted: Duration?
    }

    private struct Chord: Sendable {
        let candidate: RuleSnapshot<Action>.Index.Candidate
        let start: Duration
        let deadline: Duration
        var participants: [Int: InputSource] = [:]

        var options: ChordOptions { candidate.row.chordOptions ?? ChordOptions() }

        func advance(_ selection: Selection, source: InputSource, immediate: Bool) -> Self? {
            let time = selection.event.timestamp
            let keep = options.allowsInterruption || !selection.interrupts || time < start
            let fallback = keep && !participants.isEmpty ? self : nil
            switch (candidate.row.trigger, selection.input(for: candidate, offset: participants.count)) {
            case (.chord(let members), let sample?) where time >= start && !participants.values.contains(source):
                let complete = participants.count + 1 == members.count
                let eligible = selection.prefers(candidate) || !complete && immediate
                let slots = members.indices.lazy.filter { participants[$0] == nil }
                func matches(_ index: Int) -> Bool { candidate.matches(sample, at: index) }
                let slot: Int? =
                    switch options.pressOrder {
                    case .forward: slots.first.flatMap { matches($0) ? $0 : nil }
                    case .reverse: slots.last.flatMap { matches($0) ? $0 : nil }
                    case .any: slots.first { sample.stroke == nil && members[$0] == sample.trigger } ?? slots.first(where: matches)
                    }
                switch slot {
                case let index? where eligible && (complete || selection.event.edge == .down):
                    var next = self
                    next.participants[index] = source
                    return next
                default: return fallback
                }
            default: return fallback
            }
        }

        var complete: Bool { participants.count == candidate.row.trigger.members?.count }
    }

    private struct Progress: Sendable {
        let candidate: RuleSnapshot<Action>.Index.Candidate
        let next: Int
        let last: Duration
        let deadline: Duration
        let participants: Set<InputSource>

        func advance(_ selection: Selection, source: InputSource) -> Self? {
            let time = selection.event.timestamp
            switch (candidate.row.trigger, selection.input(for: candidate, offset: next)) {
            case (.sequence(let steps), let sample?) where time >= last && (next == 0 || time < deadline) && candidate.matches(sample, at: next):
                let timing = candidate.timing
                let limit = time.deadline(after: timing.sequence ?? timing.doublePress)
                let offset = steps.index(after: next)
                return offset == steps.endIndex || time < limit ? Self(candidate: candidate, next: offset, last: time, deadline: limit, participants: participants.union([source])) : nil
            case (_, let sample?) where next == 1 && time >= last && participants.contains(source) && candidate.matches(sample, at: 0): return nil
            default: return next > 0 && time < deadline && (time < last || !selection.interrupts) ? self : nil
            }
        }

        var complete: Bool { next == candidate.row.trigger.members?.endIndex }
    }

    private var chords: [Chord] = []
    private var completed: [Match] = []
    private var sequences: [Progress] = []

    var deadlines: some Sequence<Duration> { chain(chords.lazy.map(\.deadline), sequences.lazy.map(\.deadline)) }

    func contains(_ source: InputSource) -> Bool { chords.contains { $0.participants.values.contains(source) } || completed.contains { $0.members.contains(source) } }

    mutating func expire(at time: Duration) {
        chords.removeAll { $0.deadline <= time }
        sequences.removeAll { $0.deadline <= time }
    }

    mutating func discardPrefixes() {
        chords.removeAll(keepingCapacity: true)
        sequences.removeAll(keepingCapacity: true)
    }

    mutating func interrupt(at time: Duration) {
        chords.removeAll { $0.start <= time && !$0.options.allowsInterruption }
        sequences.removeAll { $0.last <= time }
    }

    mutating func markInterruption(at time: Duration, excluding source: InputSource?) {
        completed = completed.map { match in
            var waiting = match
            waiting.interrupted = match.interrupted ?? (time >= match.press.event.timestamp && source != InputSource(match.press.event) ? time : nil)
            return waiting
        }
    }

    mutating func release(_ source: InputSource, cancelled: Bool) {
        chords.removeAll { $0.participants.values.contains(source) }
        completed.removeAll { cancelled && $0.members.contains(source) }
        sequences.removeAll { cancelled && $0.participants.contains(source) }
    }

    mutating func cancel(device: UUID?) {
        func applies(_ source: InputSource) -> Bool { device == nil || source.device == device }
        chords.removeAll { $0.participants.values.contains(where: applies) }
        completed.removeAll { $0.members.contains(where: applies) }
        sequences.removeAll { $0.participants.contains(where: applies) }
    }

    // --- [RECOGNITION] -----------------------------------------------------------------

    mutating func receive(_ selection: Selection, immediate: Bool) {
        let time = selection.event.timestamp
        let source = InputSource(selection.event)
        let starts = selection.starts(selection.index.chords(containing:)).lazy.compactMap { candidate -> Chord? in
            let deadline = time.deadline(after: candidate.timing.chord)
            return time < deadline ? Chord(candidate: candidate, start: time, deadline: deadline) : nil
        }
        let advanced = chain(chords, starts).compactMap { $0.advance(selection, source: source, immediate: immediate) }
        let (partial, matches) = advanced.partitioned(by: \.complete)
        chords = partial
        completed.append(contentsOf: matches.lazy.map { chord in Match(press: selection.press(chord.candidate), members: chord.participants.sorted(using: KeyPathComparator(\.key)).map(\.value)) })

        let initial = selection.starts(selection.index.sequences(startingWith:)).lazy.map { Progress(candidate: $0, next: 0, last: time, deadline: time, participants: []) }
        let progress = chain(sequences, initial).compactMap { $0.advance(selection, source: source) }
        let (continuing, endings) = progress.partitioned(by: \.complete)
        sequences = continuing
        completed.append(contentsOf: endings.lazy.map(\.candidate).filter(selection.prefers).map { Match(press: selection.press($0), members: [source]) })
    }

    mutating func resolve() -> [Match] {
        switch completed.first {
        case nil: return []
        case .some: break
        }
        completed.sort { first, second in first.press.candidate.precedes(second.press.candidate) }
        var prefixes = exchange(&chords, with: [])
        var choices = exchange(&completed, with: [])
        let winners = Array(
            sequence(state: ()) { _ -> Match? in
                choices.first { match in
                    match.press.event.edge != .down
                        || !prefixes.contains { prefix in prefix.candidate.precedes(match.press.candidate) && match.members.allSatisfy { prefix.participants.values.contains($0) } }
                }.map { winner in
                    prefixes.removeAll { $0.participants.values.contains(where: winner.members.contains) }
                    choices.removeAll { $0.members.contains(where: winner.members.contains) }
                    return winner
                }
            })
        (chords, completed) = (prefixes, choices)
        return winners
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension InputTrigger {
    struct Sample {
        let trigger: InputTrigger
        let stroke: Stroke?
        let flags: CGEventFlags
        let context: InputContext
        let edge: InputEdge
        let hasMotion: Bool

        init(_ event: NormalizedInput, in context: InputContext) {
            trigger = event.trigger
            flags = event.modifiers
            edge = event.edge
            hasMotion = event.hasMotion
            self.context = context
            stroke =
                switch event.trigger {
                case .stroke(let points): Stroke(points)
                default: nil
                }
        }

        private init(_ trigger: InputTrigger, replacing original: Self, flags: CGEventFlags) {
            var context = original.context
            context.changed = true
            (self.trigger, self.flags, self.context) = (trigger, flags, context)
            (edge, hasMotion) = (original.edge, original.hasMotion)
            stroke =
                switch trigger {
                case .stroke where trigger == original.trigger: original.stroke
                case .stroke(let points): Stroke(points)
                default: nil
                }
        }

        func substituting<Action: Codable & Hashable & Sendable>(_ candidate: RuleSnapshot<Action>.Index.Candidate, using projection: (Action) -> InputTrigger?) -> Self? {
            let output = candidate.outputs(in: context).first { $0.phase == .pressed && !$0.lazy }
            return output.flatMap { output in
                projection(output.action).map { trigger in
                    let row = candidate.row
                    let remaining = flags.match(required: row.required, allowing: row.allowed)?.remaining ?? flags
                    return Self(trigger, replacing: self, flags: remaining.union(CGEventFlags(output.modifiers)))
                }
            }
        }
    }
}
