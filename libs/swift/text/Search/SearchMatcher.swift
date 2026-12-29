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
        case initials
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
        words = matching == .phrase ? [] : phrase.split { !$0.isWordPart }.sorted { first, second in first.count > second.count }
        letters = matching == .fuzzy ? phrase.filter(\.isWordPart) : []
        positions = Dictionary(grouping: letters.indices.reversed()) { [letters] in letters[$0] }
        required = words.isEmpty ? LetterSet(phrase) : LetterSet(words.joined())
    }

    public var isEmpty: Bool { phrase.isEmpty }

    // --- [RANKING]

    public func ranked<Entry>(_ entries: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [Entry] {
        let breaker = WordBreaker(locale: folding.locale)
        return ranked(entries, limit: limit) { entry in candidate(entry).flatMap { isEmpty ? 0 : hit(in: $0, title: folding.folded($0.title), breaker: breaker)?.distance } }
    }

    func ranked<Entry>(_ entries: some Sequence<Entry>, limit: Int?, distance: (Entry) -> Double?) -> [Entry] {
        let count = limit ?? .max
        switch count {
        case ...0: return []
        case _ where isEmpty: return withoutActuallyEscaping(distance) { distance in Array(entries.lazy.filter { distance($0) != nil }.prefix(count)) }
        default:
            let hits = entries.compactMap { entry in distance(entry).map { (entry: entry, distance: $0) } }
            return hits.min(count: count) { left, right in left.distance < right.distance }.map(\.entry)
        }
    }

    // --- [MATCHING]

    public func matches(_ text: String) -> Bool { hit(in: SearchableCandidate(title: text), title: folding.folded(text), breaker: WordBreaker(locale: folding.locale)) != nil }

    public func match(_ candidate: SearchableCandidate) -> Match? {
        let (title, subtitle) = (folding.traced(candidate.title), candidate.subtitle.map(folding.traced))
        return hit(in: candidate, title: title.folded, subtitle: subtitle?.folded, breaker: WordBreaker(locale: folding.locale)).map { found in
            Match(distance: found.distance, title: title.sources(of: found.title), subtitle: subtitle?.sources(of: found.subtitle) ?? [])
        }
    }

    func admits(_ letters: LetterSet) -> Bool { letters.isSuperset(of: required) }

    private func hit(in candidate: SearchableCandidate, title: String, subtitle: String? = nil, breaker: WordBreaker) -> Hit? {
        switch nearestPhrase(in: title, starts: breaker.starts) {
        case let match?: return match
        case nil:
            let folded = folding.folded(candidate, title: title, subtitle: subtitle)
            return admits(folded.letters) ? hit(beyondPhrase: folded, starts: breaker.starts) : nil
        }
    }

    func hit(in candidate: FoldedCandidate, starts: (String) -> [String.Index]) -> Hit? { nearestPhrase(in: candidate.title, starts: starts) ?? hit(beyondPhrase: candidate, starts: starts) }

    private func hit(beyondPhrase candidate: FoldedCandidate, starts: (String) -> [String.Index]) -> Hit? { words.isEmpty ? phrase(beside: candidate) : spread(over: candidate, starts: starts) }

    private func nearestPhrase(in title: String, starts: (String) -> [String.Index]) -> Hit? {
        switch isEmpty {
        case true: Hit(.title)
        case false:
            title.firstRange(of: phrase).map { first in
                let occurrences = sequence(first: first) { range in title[range.lowerBound...].dropFirst().firstRange(of: phrase) }
                let opening = (range: first, tier: tier(of: first, in: title, starts: starts))
                let nearest =
                    first.lowerBound == title.startIndex
                    ? opening
                    : occurrences.dropFirst().reduce(opening) { best, range in
                        let current = tier(of: range, in: title, starts: starts)
                        return current.rawValue < best.tier.rawValue ? (range, current) : best
                    }
                return Hit(nearest.tier, title: RangeSet(nearest.range))
            }
        }
    }

    private func tier(of range: Range<String.Index>, in title: String, starts: (String) -> [String.Index]) -> Tier {
        switch (title[..<range.lowerBound].last?.isWordPart, title[range.upperBound...].first?.isWordPart) {
        case (nil, nil): .title
        case (nil, let continues?): continues ? .opening : .openingWord
        case (true, _): !title[range.lowerBound].isASCII && starts(title).contains(range.lowerBound) ? .wordStart : .inside
        case (false, let continues): continues == true ? .wordStart : .word
        }
    }

    private func phrase(beside candidate: FoldedCandidate) -> Hit? {
        candidate.keywords.firstNonNil { $0.firstRange(of: phrase) }.map { _ in Hit(.keywords) } ?? candidate.subtitle.firstRange(of: phrase).map { Hit(.subtitle, subtitle: RangeSet($0)) }
    }

    private func spread(over candidate: FoldedCandidate, starts: (String) -> [String.Index]) -> Hit? {
        let title = consume(words, in: candidate.title, starts: starts)
        let beside = candidate.keywords.reduce(title.pending) { pending, keyword in pending.isEmpty ? pending : consume(pending, in: keyword, starts: starts).pending }
        let spelled = beside.isEmpty || letters.isEmpty || !admits(candidate.titleLetters) ? nil : nearestLetters(in: candidate.title, starts: starts(candidate.title))
        switch (title.pending.isEmpty, beside.isEmpty, spelled) {
        case (true, _, _): return Hit(.words, title: title.ranges)
        case (false, true, _): return Hit(.keywords, title: title.ranges)
        case (false, false, let hit?): return hit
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

    private func nearestLetters(in title: String, starts: [String.Index]) -> Hit? {
        let places = Array(title.indices.enumerated())
        let initials = starts.count < letters.count ? nil : tightestWindow(over: places.filter { [boundaries = Set(starts)] in boundaries.contains($0.element) }, of: title, as: .initials)
        return initials ?? tightestWindow(over: places, of: title, as: .letters)
    }

    private func tightestWindow(over places: [(offset: Int, element: String.Index)], of title: String, as tier: Tier) -> Hit? {
        let initial = (starts: [Int?](repeating: nil, count: letters.count), best: Range<Int>?.none)
        let window = places.reduce(into: initial) { state, place in
            let character = title[place.element]
            positions[character]?.forEach { index in state.starts[index] = index == 0 ? place.offset : state.starts[index - 1] }
            let window = character == letters.last ? state.starts[letters.count - 1].map { $0..<(place.offset + 1) } : nil
            state.best = window.map { window in state.best.map { best in window.count < best.count ? window : best } ?? window } ?? state.best
        }.best
        return window.map { window in Hit(tier, gap: window.count - letters.count, title: letterRanges(over: places.drop { place in place.offset < window.lowerBound }, of: title)) }
    }

    private func letterRanges(over places: ArraySlice<(offset: Int, element: String.Index)>, of title: String) -> RangeSet<String.Index> {
        var rest = places
        let ranges = letters.compactMap { letter -> Range<String.Index>? in
            rest.firstIndex { place in title[place.element] == letter }.map { position in
                let start = rest[position].element
                rest = rest[(position + 1)...]
                return start..<title.index(after: start)
            }
        }
        return RangeSet(ranges)
    }
}
