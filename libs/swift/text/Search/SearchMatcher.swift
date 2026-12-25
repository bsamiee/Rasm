internal import Algorithms
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SearchableCandidate: Equatable, Sendable {
    public let title: String
    @Init(default: []) public let keywords: [String]
    @Init(default: nil) public let subtitle: String?
}

public struct SearchMatcher: Sendable {
    public enum Matching: Equatable, Sendable {
        case phrase
        case words
        case fuzzy
    }

    public struct Match: Equatable, Sendable {
        public let distance: Double
        public let title: [Range<String.Index>]
        public let subtitle: [Range<String.Index>]
    }

    enum Tier: Int {
        case title
        case openingWord
        case opening
        case word
        case wordStart
        case inside
        case words
        case keywords
        case letters
        case subtitle
        case meaning
    }

    struct Hit {
        let distance: Double
        let title: RangeSet<String.Index>
        let subtitle: RangeSet<String.Index>

        init(_ tier: Tier, gap: Int = 0, title: RangeSet<String.Index> = RangeSet(), subtitle: RangeSet<String.Index> = RangeSet()) {
            (distance, self.title, self.subtitle) = (Double(tier.rawValue) + Double(gap) / Double(gap + 1), title, subtitle)
        }
    }

    private let folding: TextFolding
    private let phrase: String
    private let words: [Substring]
    private let letters: [Character]
    private let positions: [Character: [Int]]
    private let required: LetterSet

    public init(_ query: some StringProtocol, locale: Locale = .current, matching: Matching = .fuzzy, folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) {
        self.init(query, matching: matching, folding: TextFolding(options: folding, locale: locale))
    }

    init(_ query: some StringProtocol, matching: Matching, folding: TextFolding) {
        let phrase = folding.folded(query)
        (self.folding, self.phrase) = (folding, phrase)
        words = matching == .phrase ? [] : phrase.split { !$0.isWordPart }.sorted { $0.count > $1.count }
        letters = matching == .fuzzy ? phrase.filter(\.isWordPart) : []
        positions = Dictionary(grouping: letters.indices.reversed()) { [letters] in letters[$0] }
        required = LetterSet(words.isEmpty ? Array(phrase) : words.flatMap(\.self))
    }

    public var isEmpty: Bool { phrase.isEmpty }

    // --- [RANKING]

    public func ranked<Entry>(_ entries: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [Entry] {
        let breaker = WordBreaker(locale: folding.locale)
        return ranked(entries, limit: limit) { entry in candidate(entry).flatMap { isEmpty ? 0 : hit(in: $0, title: folding.folded($0.title), breaker: breaker)?.distance } }
    }

    func ranked<Entry>(_ entries: some Sequence<Entry>, limit: Int?, distance: (Entry) -> Double?) -> [Entry] {
        withoutActuallyEscaping(distance) { distance in
            let hits = entries.enumerated().lazy.compactMap { offset, entry in distance(entry).map { (entry: entry, distance: $0, offset: offset) } }
            func precedes(_ left: (entry: Entry, distance: Double, offset: Int), _ right: (entry: Entry, distance: Double, offset: Int)) -> Bool {
                (left.distance, left.offset) < (right.distance, right.offset)
            }
            return (limit.map { hits.min(count: max(0, $0), sortedBy: precedes) } ?? hits.sorted(by: precedes)).map(\.entry)
        }
    }

    // --- [MATCHING]

    public func matches(_ text: String) -> Bool { hit(in: SearchableCandidate(title: text), title: folding.folded(text), breaker: WordBreaker(locale: folding.locale)) != nil }

    public func match(_ candidate: SearchableCandidate) -> Match? {
        let (title, subtitle) = (folding.traced(candidate.title), candidate.subtitle.map(folding.traced))
        return hit(in: candidate, title: title.folded, breaker: WordBreaker(locale: folding.locale)).map { found in
            Match(distance: found.distance, title: title.sources(of: found.title), subtitle: subtitle?.sources(of: found.subtitle) ?? [])
        }
    }

    func admits(_ letters: LetterSet) -> Bool { letters.isSuperset(of: required) }

    private func hit(in candidate: SearchableCandidate, title: String, breaker: WordBreaker) -> Hit? {
        nearestPhrase(in: title) ?? hit(beyondPhrase: folding.folded(candidate, title: title), starts: breaker.starts)
    }

    func hit(in candidate: FoldedCandidate, starts: (String) -> [String.Index]) -> Hit? { nearestPhrase(in: candidate.title) ?? hit(beyondPhrase: candidate, starts: starts) }

    private func hit(beyondPhrase candidate: FoldedCandidate, starts: (String) -> [String.Index]) -> Hit? {
        switch (admits(candidate.letters), words.isEmpty) {
        case (false, _): nil
        case (true, true): phrase(beside: candidate)
        case (true, false): spread(over: candidate, starts: starts)
        }
    }

    private func nearestPhrase(in title: String) -> Hit? {
        isEmpty ? Hit(.title) : title.ranges(ofFolded: phrase).map { range in (range: range, tier: tier(of: range, in: title)) }.min { $0.tier.rawValue < $1.tier.rawValue }.map { nearest in
            Hit(nearest.tier, title: RangeSet(nearest.range))
        }
    }

    private func tier(of range: Range<String.Index>, in title: String) -> Tier {
        switch (title[..<range.lowerBound].last?.isWordPart, title[range.upperBound...].first?.isWordPart) {
        case (nil, nil): .title
        case (nil, let continues?): continues ? .opening : .openingWord
        case (true, _): .inside
        case (false, let continues): continues == true ? .wordStart : .word
        }
    }

    private func phrase(beside candidate: FoldedCandidate) -> Hit? {
        let found = chain(candidate.keywords.lazy.map { (keyword: true, text: $0) }, [(keyword: false, text: candidate.subtitle)]).firstNonNil { field in
            field.text.ranges(ofFolded: phrase).first { _ in true }.map { range in (field.keyword, range) }
        }
        return found.map { keyword, range in keyword ? Hit(.keywords) : Hit(.subtitle, subtitle: RangeSet(range)) }
    }

    private func spread(over candidate: FoldedCandidate, starts: (String) -> [String.Index]) -> Hit? {
        let title = consume(words, in: candidate.title, starts: starts)
        let beside = candidate.keywords.reduce(title.pending) { pending, keyword in pending.isEmpty ? pending : consume(pending, in: keyword, starts: starts).pending }
        switch (title.pending.isEmpty, beside.isEmpty, beside.isEmpty || !admits(candidate.titleLetters) ? nil : tightestWindow(in: candidate.title)) {
        case (true, _, _): return Hit(.words, title: title.ranges)
        case (false, true, _): return Hit(.keywords, title: title.ranges)
        case (false, false, let window?): return Hit(.letters, gap: window.count - letters.count, title: letterRanges(in: candidate.title, window: window))
        case (false, false, nil):
            let subtitle = consume(beside, in: candidate.subtitle, starts: starts)
            return subtitle.pending.isEmpty ? Hit(.subtitle, title: title.ranges, subtitle: subtitle.ranges) : nil
        }
    }

    private func consume(_ words: [Substring], in text: String, starts: (String) -> [String.Index]) -> (pending: [Substring], ranges: RangeSet<String.Index>) {
        let taken = words.reduce(into: (starts: starts(text), pending: [Substring](), ranges: RangeSet<String.Index>())) { state, word in
            switch state.starts.firstIndex(where: { text[$0...].hasPrefix(word) }) {
            case let position?:
                let start = state.starts.remove(at: position)
                state.ranges.insert(contentsOf: start..<text[start...].prefix(word.count).endIndex)
            case nil: state.pending.append(word)
            }
        }
        return (taken.pending, taken.ranges)
    }

    private func tightestWindow(in title: String) -> Range<Int>? {
        let initial = (starts: [Int?](repeating: nil, count: letters.count), best: Range<Int>?.none)
        return letters.isEmpty
            ? nil
            : title.enumerated().reduce(into: initial) { state, character in
                positions[character.element]?.forEach { index in state.starts[index] = index == 0 ? character.offset : state.starts[index - 1] }
                let window = character.element == letters.last ? state.starts[letters.count - 1].map { $0..<(character.offset + 1) } : nil
                state.best = window.map { window in state.best.map { best in window.count < best.count ? window : best } ?? window } ?? state.best
            }.best
    }

    private func letterRanges(in title: String, window: Range<Int>) -> RangeSet<String.Index> {
        var rest = title.dropFirst(window.lowerBound).prefix(window.count)
        return RangeSet(
            letters.compactMap { letter in
                rest.firstIndex(of: letter).map { index in
                    rest = rest[title.index(after: index)...]
                    return index..<title.index(after: index)
                }
            })
    }
}
