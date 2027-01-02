internal import Algorithms
internal import CoreGraphics
internal import Foundation
internal import Keyboard

// --- [TYPES] ---------------------------------------------------------------------------

struct Combinations<Action: Codable & Hashable & Sendable>: Sendable {
    struct Selection: Sendable {
        let event: PhysicalEvent
        let index: RuleSnapshot<Action>.Index
        let candidate: RuleSnapshot<Action>.Index.Candidate?
        private let sample: Trigger.Sample

        init(_ event: PhysicalEvent, in context: RuleContext, index: RuleSnapshot<Action>.Index) {
            let sample = Trigger.Sample(event, in: context)
            (self.event, self.index, self.sample) = (event, index, sample)
            candidate = index.match(sample)
        }

        var interrupts: Bool { event.interruptsPress && candidate?.binding.disposition != .consume }

        var combines: Bool {
            switch event.edge {
            case .down, .pulse: index.hasCombinations
            case .change: index.changes.contains(event.trigger) || event.trigger.wildcard.map(index.changes.contains) == true
            case .up, .cancel: false
            }
        }

        func press(_ choice: RuleSnapshot<Action>.Index.Candidate) -> Press<Action> { Press(choice, event: event, context: sample.context) }

        func input(for choice: RuleSnapshot<Action>.Index.Candidate, offset: Int) -> Trigger.Sample? {
            let completing = choice.binding.trigger.members?.count == offset + 1
            return offset > 0 || choice.accepts(sample, completing: completing) ? sample : nil
        }

        func prefers(_ choice: RuleSnapshot<Action>.Index.Candidate) -> Bool { candidate.map(choice.precedes) ?? true }
    }

    struct Match: Sendable {
        let press: Press<Action>
        let members: [PhysicalEvent.Source]
        var interrupted: (time: Duration, cause: Press<Action>.Interruption)?
        var releaseDeadline: Duration?
        var released: [PhysicalEvent.Source] = []

        mutating func acceptsRelease(_ source: PhysicalEvent.Source) -> Bool {
            let order = press.candidate.binding.chordOptions?.releaseOrder
            let position = order == .reverse ? members.count - released.count - 1 : released.count
            let applies = releaseDeadline != nil && members.contains(source)
            let accepted = applies && members[position] == source
            released = accepted ? released + [source] : released
            releaseDeadline = released.count + 1 == members.count ? nil : releaseDeadline
            return !applies || accepted
        }
    }

    private struct Chord: Sendable {
        let candidate: RuleSnapshot<Action>.Index.Candidate
        let initial: Selection
        var start: Duration { initial.event.timestamp }
        let deadline: Duration
        var participants: [Int: PhysicalEvent.Source] = [:]

        var options: ChordOptions { candidate.binding.chordOptions ?? ChordOptions() }

        func advance(_ selection: Selection, source: PhysicalEvent.Source) -> Self? {
            let time = selection.event.timestamp
            let keep = options.allowsInterruption || !selection.interrupts || time < start
            let fallback = keep && !participants.isEmpty ? self : nil
            switch (candidate.binding.trigger, selection.input(for: candidate, offset: participants.count)) {
            case (.chord(let members), let sample?) where time >= start && !participants.values.contains(source):
                let complete = participants.count + 1 == members.count
                let eligible = !participants.isEmpty || selection.prefers(candidate)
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

        var isComplete: Bool { participants.count == candidate.binding.trigger.members?.count }
    }

    private struct Progress: Sendable {
        let candidate: RuleSnapshot<Action>.Index.Candidate
        let next: Int
        let last: Duration
        let deadline: Duration
        let participants: Set<PhysicalEvent.Source>

        func advance(_ selection: Selection, source: PhysicalEvent.Source) -> Self? {
            let time = selection.event.timestamp
            switch (candidate.binding.trigger, selection.input(for: candidate, offset: next)) {
            case (.sequence(let steps), let sample?) where time >= last && (next == 0 || time < deadline) && candidate.matches(sample, at: next):
                let timing = candidate.timing
                let limit = time.deadline(after: timing.sequence ?? timing.doublePress)
                let offset = steps.index(after: next)
                return offset == steps.endIndex || time < limit ? Self(candidate: candidate, next: offset, last: time, deadline: limit, participants: participants.union([source])) : nil
            case (_, let sample?) where next == 1 && time >= last && participants.contains(source) && candidate.matches(sample, at: 0): return nil
            default: return next > 0 && time < deadline && (time < last || !selection.interrupts) ? self : nil
            }
        }

        var isComplete: Bool { next == candidate.binding.trigger.members?.endIndex }
    }

    private var chords: [Chord] = []
    private var completed: [Match] = []
    private var sequences: [Progress] = []

    var deadlines: some Sequence<Duration> { chain(chain(chords.lazy.map(\.deadline), sequences.lazy.map(\.deadline)), completed.lazy.compactMap(\.releaseDeadline)) }

    var isIdle: Bool { chords.isEmpty && completed.isEmpty }

    func contains(_ source: PhysicalEvent.Source) -> Bool { chords.contains { $0.participants.values.contains(source) } || completed.contains { $0.members.contains(source) } }

    mutating func expire(at time: Duration) {
        completed.indices.filter { completed[$0].releaseDeadline.map { $0 <= time } == true }.forEach { completed[$0].releaseDeadline = nil }
        chords.removeAll { $0.deadline <= time }
        sequences.removeAll { $0.deadline <= time }
    }

    mutating func discardPrefixes() {
        chords.removeAll(keepingCapacity: true)
        completed.removeAll(keepingCapacity: true)
        sequences.removeAll(keepingCapacity: true)
    }

    mutating func interrupt(at time: Duration) {
        chords.removeAll { $0.start <= time && !$0.options.allowsInterruption }
        sequences.removeAll { $0.last <= time }
    }

    mutating func markInterruption(_ cause: Press<Action>.Interruption, at time: Duration, excluding source: PhysicalEvent.Source?) {
        completed = completed.map { match in
            var waiting = match
            waiting.interrupted = match.interrupted ?? (time >= match.press.event.timestamp && source.map(match.members.contains) != true ? (time, cause) : nil)
            return waiting
        }
    }

    mutating func release(_ source: PhysicalEvent.Source, cancelled: Bool) {
        chords.removeAll { $0.participants.values.contains(source) }
        completed = completed.compactMap { match in
            var next = match
            return !(cancelled && next.members.contains(source)) && next.acceptsRelease(source) ? next : nil
        }
        sequences.removeAll { cancelled && $0.participants.contains(source) }
    }

    mutating func cancel(device: UUID?) {
        func applies(_ source: PhysicalEvent.Source) -> Bool { device == nil || source.device == device }
        chords.removeAll { $0.participants.values.contains(where: applies) }
        completed.removeAll { $0.members.contains(where: applies) }
        sequences.removeAll { $0.participants.contains(where: applies) }
    }

    // --- [RECOGNITION]

    mutating func receive(_ selection: Selection) {
        let time = selection.event.timestamp
        let source = PhysicalEvent.Source(selection.event)
        let starts = selection.index.chords(containing: selection.event.trigger).lazy.compactMap { candidate -> Chord? in
            let deadline = time.deadline(after: candidate.timing.chord)
            return time < deadline ? Chord(candidate: candidate, initial: selection, deadline: deadline) : nil
        }
        let advanced = chain(chords, starts).compactMap { $0.advance(selection, source: source) }
        let (partial, matches) = advanced.partitioned(by: \.isComplete)
        chords = partial
        completed.append(
            contentsOf: matches.lazy.map { chord in
                Match(
                    press: chord.initial.press(chord.candidate), members: chord.participants.sorted(using: KeyPathComparator(\.key)).map(\.value),
                    releaseDeadline: chord.options.releaseOrder == .any ? nil : chord.deadline)
            })

        let initial = selection.index.sequences(startingWith: selection.event.trigger).lazy.map { Progress(candidate: $0, next: 0, last: time, deadline: time, participants: []) }
        let progress = chain(sequences, initial).compactMap { $0.advance(selection, source: source) }
        let (continuing, endings) = progress.partitioned(by: \.isComplete)
        sequences = continuing
        completed.append(contentsOf: endings.lazy.map(\.candidate).filter(selection.prefers).map { Match(press: selection.press($0), members: [source]) })
    }

    mutating func resolve() -> [Match] {
        completed.sort { first, second in first.press.candidate.precedes(second.press.candidate) }
        var prefixes = exchange(&chords, with: [])
        var choices = exchange(&completed, with: [])
        let winners = Array(
            sequence(state: ()) { _ -> Match? in
                choices.first { match in
                    match.releaseDeadline == nil
                        && (match.press.event.edge != .down
                            || !prefixes.contains { prefix in prefix.candidate.precedes(match.press.candidate) && match.members.allSatisfy { prefix.participants.values.contains($0) } })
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

extension Trigger {
    struct Sample: Sendable {
        let trigger: Trigger
        let stroke: PointerPath?
        let flags: CGEventFlags
        let context: RuleContext
        let edge: PhysicalEvent.Edge
        let hasMotion: Bool
        let integerValue: Int

        init(_ event: PhysicalEvent, in context: RuleContext) {
            trigger = event.trigger
            flags = event.modifiers
            integerValue = event.integerValue
            edge = event.edge
            hasMotion = event.hasMotion
            self.context = context
            stroke =
                switch event.trigger {
                case .stroke(let points): PointerPath(points)
                default: nil
                }
        }
    }
}
