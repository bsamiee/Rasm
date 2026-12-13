internal import Algorithms
public import Foundation
internal import HeapModule
internal import NaturalLanguage

// --- [MODELS] --------------------------------------------------------------------------

public struct SearchableCandidate: Equatable, Sendable {
    public let title: String
    public let keywords: [String]
    public let subtitle: String?

    public init(title: String, keywords: [String] = [], subtitle: String? = nil) {
        self.title = title
        self.keywords = keywords
        self.subtitle = subtitle
    }
}

public struct SearchMatcher: Sendable {
    // --- [TYPES]

    public struct Policy: Equatable, Sendable {
        public enum Matching: Equatable, Sendable {
            case phrase
            case words
            case fuzzy
        }

        public var matching: Matching
        public var folding: String.CompareOptions

        public init(matching: Matching = .fuzzy, folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) {
            self.matching = matching
            self.folding = folding
        }
    }

    public struct Match: Equatable, Sendable {
        public let score: Double
        public let title: [Range<String.Index>]
        public let subtitle: [Range<String.Index>]
    }

    private enum CharacterKind {
        case whitespace
        case content
    }

    private struct Ranked<Entry>: Comparable {
        let entry: Entry
        let score: Double
        let offset: Int

        static func == (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.offset) == (rhs.score, rhs.offset) }

        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.offset) < (rhs.score, rhs.offset) }
    }

    private struct Text {
        var value = ""
        var origins: [(range: Range<String.Index>, units: Range<Int>)]?

        func sourceRanges(_ matches: RangeSet<String.Index>) -> [Range<String.Index>] {
            let spans = matches.ranges.reduce(into: (end: value.startIndex, offset: 0, ranges: [Range<Int>]())) { state, match in
                let start = state.offset + value.utf16.distance(from: state.end, to: match.lowerBound)
                let end = start + value.utf16.distance(from: match.lowerBound, to: match.upperBound)
                state.end = match.upperBound
                state.offset = end
                state.ranges.append(start..<end)
            }.ranges
            switch origins {
            case let origins? where !spans.isEmpty:
                let sources = origins.reduce(into: (remaining: spans[...], ranges: RangeSet<String.Index>())) { state, origin in
                    state.remaining = state.remaining.drop(while: { span in span.upperBound <= origin.units.lowerBound })
                    switch state.remaining.first {
                    case let span? where span.overlaps(origin.units): state.ranges.insert(contentsOf: origin.range)
                    default: ()
                    }
                }
                return Array(sources.ranges.ranges)
            default: return []
            }
        }
    }

    // --- [QUERY]

    private let locale: Locale
    private let policy: Policy
    private let phrase: String
    private let words: [Substring]
    private let letters: [Character]
    private let positions: [Character: [Int]]

    public init(_ query: some StringProtocol, locale: Locale = .current, policy: Policy = .init()) {
        self.locale = locale
        self.policy = policy
        let normalized = Self.normalize(String(query), locale: locale, folding: policy.folding).value
        phrase = normalized
        let tokens = normalized.split(separator: " ")
        words = tokens.map { token in (token: token, length: token.count) }.sorted { lhs, rhs in lhs.length > rhs.length }.map(\.token)
        let characters: [Character] = policy.matching == .fuzzy ? tokens.flatMap(\.self) : []
        letters = characters
        positions = Dictionary(grouping: characters.indices.reversed()) { characters[$0] }
    }

    public var isEmpty: Bool { phrase.isEmpty }

    // --- [RANKING]

    public static func ranked<Entry>(_ data: some Sequence<Entry>, limit: Int? = nil, score: (Entry) -> Double?) -> [Entry] {
        rankedEntries(data, limit: limit) { entry in score(entry).map { (entry, $0) } }.entries
    }

    public func ranked<Entry>(_ data: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [Entry] {
        Self.ranked(data, limit: limit) { entry in candidate(entry).flatMap { evaluate($0)?.score } }
    }

    public func rankedMatches<Entry>(_ data: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [(entry: Entry, match: Match)] {
        let winners = Self.rankedEntries(data, limit: limit) { entry in candidate(entry).flatMap { fields in evaluate(fields).map { result in ((entry, fields), result.score) } } }.entries
        return winners.compactMap { entry, fields in match(fields).map { (entry, $0) } }
    }

    static func rankedEntries<Input, Entry>(_ data: some Sequence<Input>, limit: Int?, scored: (Input) -> (Entry, Double)?) -> (entries: [Entry], count: Int) {
        func hit(offset: Int, input: Input) -> Ranked<Entry>? { scored(input).flatMap { entry, score in score.isFinite ? Ranked(entry: entry, score: score, offset: offset) : nil } }
        switch limit {
        case let count? where count <= 0: return ([], 0)
        case let limit?:
            let best = data.enumerated().reduce(into: (heap: Heap<Ranked<Entry>>(), count: 0)) { state, item in
                switch hit(offset: item.offset, input: item.element) {
                case let match?:
                    state.count += 1
                    switch state.heap.count == limit ? state.heap.max : nil {
                    case nil: state.heap.insert(match)
                    case let worst? where match < worst: _ = state.heap.replaceMax(with: match)
                    case _?: ()
                    }
                case nil: ()
                }
            }
            return (best.heap.unordered.sorted().map(\.entry), best.count)
        case nil:
            let entries = data.enumerated().compactMap { offset, input in hit(offset: offset, input: input) }.sorted().map(\.entry)
            return (entries, entries.count)
        }
    }

    // --- [MATCHING]

    public func match(_ candidate: SearchableCandidate) -> Match? { evaluate(candidate, highlighting: true) }

    public func score(title: String, keywords: [String] = [], subtitle: String? = nil) -> Double? { evaluate(.init(title: title, keywords: keywords, subtitle: subtitle))?.score }

    public func emphasis(title: String, keywords: [String] = [], subtitle: String? = nil) -> (title: [Range<String.Index>], subtitle: [Range<String.Index>]) {
        match(.init(title: title, keywords: keywords, subtitle: subtitle)).map { result in (result.title, result.subtitle) } ?? ([], [])
    }

    private func evaluate(_ candidate: SearchableCandidate, highlighting: Bool = false) -> Match? {
        func normalized(_ value: String, highlighting: Bool) -> Text { Self.normalize(value, locale: locale, folding: policy.folding, highlighting: highlighting) }

        let title = isEmpty ? Text() : normalized(candidate.title, highlighting: highlighting)
        func result(_ score: Double, _ ranges: @autoclosure () -> RangeSet<String.Index>, subtitle: [Range<String.Index>] = []) -> Match {
            Match(score: score, title: highlighting ? title.sourceRanges(ranges()) : [], subtitle: subtitle)
        }

        func consume(_ pending: [Substring], in text: String, highlighting: Bool) -> (pending: [Substring], ranges: RangeSet<String.Index>) {
            switch policy.matching {
            case .phrase: text.range(of: phrase).map { ([], highlighting ? RangeSet($0) : RangeSet()) } ?? (pending, RangeSet())
            case .words, .fuzzy: Self.consume(pending, in: text, highlighting: highlighting)
            }
        }

        let value = title.value
        let directMatch: Match? =
            switch value {
            case phrase: result(0, RangeSet(value.startIndex..<value.endIndex))
            case _ where value.hasPrefix(phrase): result(1, RangeSet(value.startIndex..<value.prefix(phrase.count).endIndex))
            default: value.range(of: phrase).map { span in result(2, RangeSet(span)) }
            }
        return directMatch ?? evaluateTokens(candidate, in: value, highlighting: highlighting, normalized: normalized, consume: consume, result: result)
    }

    private func evaluateTokens(
        _ candidate: SearchableCandidate, in value: String, highlighting: Bool, normalized: (String, Bool) -> Text,
        consume: ([Substring], String, Bool) -> (pending: [Substring], ranges: RangeSet<String.Index>), result: (Double, @autoclosure () -> RangeSet<String.Index>, [Range<String.Index>]) -> Match
    ) -> Match? {
        let inTitle = policy.matching == .phrase || words.count == 1 ? (pending: words, ranges: RangeSet<String.Index>()) : consume(words, value, highlighting)
        switch inTitle.pending.first {
        case nil: return result(2, inTitle.ranges, [])
        case _?:
            let window = policy.matching == .fuzzy && letters.count <= value.utf8.count ? matchingWindow(in: value) : nil
            switch window {
            case let range?:
                let gap = Double(range.count - letters.count)
                return result(3 + gap / (gap + 1), subsequenceRanges(in: value, window: range), [])
            case nil:
                let remaining = candidate.keywords.reduce(inTitle.pending) { pending, keyword in pending.isEmpty ? pending : consume(pending, normalized(keyword, false).value, false).pending }
                return switch remaining.first {
                case nil: result(4, inTitle.ranges, [])
                case _?:
                    candidate.subtitle.flatMap { text in
                        let subtitle = normalized(text, highlighting)
                        let consumed = consume(remaining, subtitle.value, highlighting)
                        return consumed.pending.isEmpty ? result(5, inTitle.ranges, subtitle.sourceRanges(consumed.ranges)) : nil
                    }
                }
            }
        }
    }

    private static func consume(_ words: [Substring], in text: String, highlighting: Bool) -> (pending: [Substring], ranges: RangeSet<String.Index>) {
        switch text.first {
        case nil: return (words, RangeSet())
        case _?:
            let boundaries = chain(
                CollectionOfOne(text.startIndex).lazy,
                text.indices.dropLast().lazy.filter { index in
                    let character = text[index]
                    return !character.isLetter && !character.isNumber
                }.map { text.index(after: $0) })
            func lexicalStarts() -> [Range<String.Index>]? {
                text.utf8.first { $0 >= 128 }.map { _ in
                    let tokenizer = NLTokenizer(unit: .word)
                    tokenizer.string = text
                    return tokenizer.tokens(for: text.startIndex..<text.endIndex)
                }
            }
            switch words.count {
            case 1:
                let word = words[0]
                let boundary = boundaries.first { text[$0...].hasPrefix(word) }
                let lexical = boundary == text.startIndex ? nil : lexicalStarts()?.first { text[$0.lowerBound...].hasPrefix(word) }?.lowerBound
                let start = boundary.map { min($0, lexical ?? $0) } ?? lexical
                return start.map { index in ([], highlighting ? RangeSet(index..<text[index...].prefix(word.count).endIndex) : RangeSet()) } ?? (words, RangeSet())
            default:
                let starts =
                    lexicalStarts().map { lexical in Dictionary(grouping: chain(boundaries, lexical.lazy.map(\.lowerBound)).uniqued().sorted()) { text[$0] } }
                    ?? Dictionary(grouping: boundaries) { text[$0] }
                let initial = (used: Set<String.Index>(), pending: [Substring](), ranges: highlighting ? RangeSet<String.Index>() : nil)
                let consumed = words.reduce(into: initial) { state, word in
                    let start = word.first.flatMap { head in starts[head]?.first { !state.used.contains($0) && text[$0...].hasPrefix(word) } }
                    switch start {
                    case let index?:
                        state.used.insert(index)
                        state.ranges?.insert(contentsOf: index..<text[index...].prefix(word.count).endIndex)
                    case nil: state.pending.append(word)
                    }
                }
                return (consumed.pending, consumed.ranges ?? RangeSet())
            }
        }
    }

    private func matchingWindow(in title: String) -> Range<Int>? {
        let last = letters.count - 1
        let hits = title.enumerated().lazy.compactMap { offset, character in positions[character].map { (offset, $0) } }
        let initial = (iterator: hits.makeIterator(), starts: [Int?](repeating: nil, count: letters.count), best: Range<Int>?.none)
        return sequence(state: initial) { state -> Range<Int>?? in
            state.best?.count == letters.count
                ? nil
                : state.iterator.next().map { offset, indices in
                    let completion = indices.first == last ? (last == 0 ? offset : state.starts[last - 1]) : nil
                    indices.forEach { index in state.starts[index] = index == 0 ? offset : state.starts[index - 1] }
                    switch completion.map({ $0..<(offset + 1) }) {
                    case let window? where window.count < (state.best?.count ?? .max): state.best = window
                    default: ()
                    }
                    return state.best
                }
        }.reduce(nil) { _, best in best }
    }

    private func subsequenceRanges(in title: String, window: Range<Int>) -> RangeSet<String.Index> {
        let start = title.index(title.startIndex, offsetBy: window.lowerBound)
        let end = title.index(start, offsetBy: window.count)
        let matches = sequence(state: (next: start, letters: letters.makeIterator())) { state in
            state.letters.next().flatMap { character in
                title[state.next..<end].firstIndex(of: character).map { lower in
                    state.next = title.index(after: lower)
                    return lower..<state.next
                }
            }
        }
        return RangeSet(matches)
    }

    // --- [NORMALIZATION]

    private static func normalize(_ source: String, locale: Locale, folding: String.CompareOptions, highlighting: Bool = false) -> Text {
        !highlighting && source.utf8.allSatisfy { $0 < 128 }
            ? Text(value: source.folding(options: folding, locale: locale).split(whereSeparator: \.isWhitespace).joined(separator: " "))
            : source.indices.lazy.flatMap { start in
                let range = start..<source.index(after: start)
                return source[range].folding(options: folding, locale: locale).lazy.map { (character: $0, source: range) }
            }.reduce(into: (text: Text(origins: highlighting ? [] : nil), offset: 0, whitespace: String.Index?.none)) { state, unit in
                let kind: CharacterKind = unit.character.isWhitespace ? .whitespace : .content
                switch (kind, state.whitespace) {
                case (.whitespace, nil) where state.offset > 0: state.whitespace = unit.source.lowerBound
                case (.whitespace, _): ()
                case (.content, let pending):
                    switch pending {
                    case let start?:
                        state.text.value.append(" ")
                        state.text.origins?.append((start..<unit.source.lowerBound, state.offset..<(state.offset + 1)))
                        state.offset += 1
                        state.whitespace = nil
                    case nil: ()
                    }
                    state.text.value.append(unit.character)
                    let next = state.offset + unit.character.utf16.count
                    state.text.origins?.append((unit.source, state.offset..<next))
                    state.offset = next
                }
            }.text
    }
}
