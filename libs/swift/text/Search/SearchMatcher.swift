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
            let gap = Double(gap)
            (distance, self.title, self.subtitle) = (Double(tier.rawValue) + gap / (gap + 1), title, subtitle)
        }
    }

    let folding: TextFolding
    private let phrase: String
    private let words: [(text: Substring, count: Int)]
    private let letters: [Character]
    private let positions: [Character: [Int]]
    private let required: LetterSet

    public init(_ query: some StringProtocol, locale: Locale = .current, matching: Matching = .fuzzy, folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) {
        self.init(query, matching: matching, folding: TextFolding(options: folding, locale: locale))
    }

    init(_ query: some StringProtocol, matching: Matching, folding: TextFolding) {
        let phrase = folding.folded(query)
        let terms = matching == .phrase ? [] : phrase.split { !$0.isWordPart }
        (self.folding, self.phrase) = (folding, phrase)
        words = terms.map { (text: $0, count: $0.count) }.sorted { first, second in first.count > second.count }
        letters = matching == .fuzzy ? terms.flatMap { $0 } : []
        positions = Dictionary(grouping: letters.indices.reversed()) { [letters] in letters[$0] }
        required = terms.isEmpty ? LetterSet(phrase) : LetterSet(terms.joined())
    }

    public var isEmpty: Bool { phrase.isEmpty }

    // --- [RANKING]

    public func ranked<Entry>(_ entries: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [Entry] {
        lazy var breaker = WordBreaker(locale: folding.locale)
        return switch limit {
        case let count? where count <= 0: []
        case _ where isEmpty: withoutActuallyEscaping(candidate) { candidate in Array(entries.lazy.filter { candidate($0) != nil }.prefix(limit ?? .max)) }
        default: Self.select(entries, limit: limit) { candidate($0).flatMap { hit(in: $0, breaker: breaker)?.distance } }.entries
        }
    }

    static func select<Entry>(_ entries: some Sequence<Entry>, limit: Int?, distance: (Entry) -> Double?) -> (entries: [Entry], count: Int) {
        let capacity = max(0, limit ?? .max)
        var hits: [(entry: Entry, distance: Double)] = []
        var cutoff = Double.infinity
        func nearest() -> [(entry: Entry, distance: Double)] {
            hits.sort { first, second in first.distance < second.distance }
            hits.removeLast(max(0, hits.count - capacity))
            return hits
        }
        let count = entries.count { entry in
            switch distance(entry) {
            case let score? where score.isFinite && capacity > 0 && score < cutoff:
                hits.append((entry, score))
                cutoff = hits.count - capacity == capacity ? nearest().last?.distance ?? .infinity : cutoff
                return true
            case let score: return score?.isFinite == true
            }
        }
        let selected = cutoff.isFinite && hits.count == capacity ? hits : nearest()
        return (selected.map(\.entry), count)
    }

    // --- [MATCHING]

    public func matches(_ text: String) -> Bool { withMatching { matches, _ in matches(text) } }
    public func match(_ candidate: SearchableCandidate) -> Match? { withMatching { _, match in match(candidate) } }

    package func withMatching<Value, Failure: Error>(_ body: ((String) -> Bool, (SearchableCandidate) -> Match?) throws(Failure) -> Value) throws(Failure) -> Value {
        lazy var breaker = WordBreaker(locale: folding.locale)
        return try body(
            { text in isEmpty || hit(in: SearchableCandidate(title: text), breaker: breaker) != nil },
            { candidate in isEmpty ? Match(distance: 0, title: [], subtitle: []) : match(candidate, breaker: breaker) })
    }

    func admits(_ letters: LetterSet) -> Bool { letters.isSuperset(of: required) }

    func hit(in candidate: SearchableCandidate, breaker: WordBreaker) -> Hit? {
        hit(in: candidate, title: folding.folded(candidate.title), subtitle: { candidate.subtitle.map(folding.folded) }, breaker: breaker, tracing: false)
    }

    func hit(in candidate: FoldedCandidate) -> Hit? {
        hit(in: candidate.title.text, starts: { candidate.title.starts }, letters: { candidate.titleLetters }, keywords: candidate.keywords, subtitle: { candidate.subtitle }, tracing: false)
    }

    private func match(_ candidate: SearchableCandidate, breaker: WordBreaker) -> Match? {
        let title = folding.traced(candidate.title)
        lazy var subtitle = candidate.subtitle.map(folding.traced)
        return hit(in: candidate, title: title.folded, subtitle: { subtitle?.folded }, breaker: breaker, tracing: true).map { found in
            Match(distance: found.distance, title: title.sources(of: found.title), subtitle: found.subtitle.isEmpty ? [] : subtitle?.sources(of: found.subtitle) ?? [])
        }
    }

    private func hit(in candidate: SearchableCandidate, title: String, subtitle: () -> String?, breaker: WordBreaker, tracing: Bool) -> Hit? {
        lazy var heading = breaker.field(title)
        func field(_ text: String) -> FoldedCandidate.Field { words.isEmpty ? FoldedCandidate.Field(text: text, starts: []) : breaker.field(text) }
        let keywords = candidate.keywords.lazy.map { field(folding.folded($0)) }
        return hit(in: title, starts: { heading.starts }, letters: { LetterSet(title) }, keywords: keywords, subtitle: { subtitle().map(field) }, tracing: tracing)
    }

    private func hit(
        in title: String, starts: () -> [String.Index], letters: () -> LetterSet, keywords: some Sequence<FoldedCandidate.Field>, subtitle: () -> FoldedCandidate.Field?, tracing: Bool
    ) -> Hit? {
        switch nearestPhrase(in: title, starts: starts, tracing: tracing) {
        case let match?: match
        case nil where !words.isEmpty: spread(over: .init(text: title, starts: starts()), titleLetters: letters, keywords: keywords, subtitle: subtitle, tracing: tracing)
        case nil:
            keywords.firstNonNil { $0.text.firstRange(of: phrase) }.map { _ in Hit(.keywords) }
                ?? subtitle()?.text.firstRange(of: phrase).map { tracing ? Hit(.subtitle, subtitle: RangeSet($0)) : Hit(.subtitle) }
        }
    }

    private func nearestPhrase(in title: String, starts: () -> [String.Index], tracing: Bool) -> Hit? {
        title.firstRange(of: phrase).map { first in
            let occurrences = sequence(first: first) { range in title[range.lowerBound...].dropFirst().firstRange(of: phrase) }
            var best = (tier: Tier.inside, range: first)
            _ = occurrences.first { range in
                let current = tier(of: range, in: title, starts: starts)
                best = current.rawValue < best.tier.rawValue ? (current, range) : best
                return current.rawValue < Tier.wordStart.rawValue
            }
            return tracing ? Hit(best.tier, title: RangeSet(best.range)) : Hit(best.tier)
        }
    }

    private func tier(of range: Range<String.Index>, in title: String, starts: () -> [String.Index]) -> Tier {
        let start = range.lowerBound
        let continues = title[range.upperBound...].first?.isWordPart == true
        switch title[..<start].last {
        case nil: return range.upperBound == title.endIndex ? .title : continues ? .opening : .openingWord
        case let previous? where !previous.isWordPart: return continues ? .wordStart : .word
        case .some where title[start].isASCII: return .inside
        case .some:
            let boundaries = starts()
            let position = boundaries.partitioningIndex { $0 >= start }
            return position < boundaries.endIndex && boundaries[position] == start ? .wordStart : .inside
        }
    }

    private func spread(over field: FoldedCandidate.Field, titleLetters: () -> LetterSet, keywords: some Sequence<FoldedCandidate.Field>, subtitle: () -> FoldedCandidate.Field?, tracing: Bool) -> Hit?
    {
        var pending = words
        func consume(_ field: FoldedCandidate.Field, tracing: Bool) -> RangeSet<String.Index> {
            var used: Set<String.Index>? = pending.count > 1 ? [] : nil
            var ranges = tracing ? RangeSet<String.Index>() : nil
            pending.removeAll { word in
                switch field.starts.first(where: { used?.contains($0) != true && field.text[$0...].hasPrefix(word.text) }) {
                case let start?:
                    used?.insert(start)
                    ranges?.insert(contentsOf: start..<field.text.index(start, offsetBy: word.count))
                    return true
                case nil: return false
                }
            }
            return ranges ?? RangeSet()
        }
        let title = consume(field, tracing: tracing)
        func settled(as tier: Tier, subtitle: RangeSet<String.Index> = RangeSet()) -> Hit? { pending.isEmpty ? Hit(tier, title: title, subtitle: subtitle) : nil }
        let named =
            settled(as: .words)
            ?? keywords.firstNonNil { keyword -> Hit? in
                _ = consume(keyword, tracing: false)
                return settled(as: .keywords)
            }
        return named ?? (letters.isEmpty || !admits(titleLetters()) ? nil : nearestLetters(in: field, tracing: tracing))
            ?? subtitle().flatMap { settled(as: .subtitle, subtitle: consume($0, tracing: tracing)) }
    }

    private func nearestLetters(in field: FoldedCandidate.Field, tracing: Bool) -> Hit? {
        let initials = field.starts.count < letters.count ? nil : tightestWindow(in: field.text, over: field.starts, as: .initials, tracing: tracing)
        return initials ?? tightestWindow(in: field.text, over: field.text.indices, as: .letters, tracing: tracing)
    }

    private func tightestWindow(in title: String, over places: some Collection<String.Index>, as tier: Tier, tracing: Bool) -> Hit? {
        let last = letters.count - 1
        var (cursor, offset) = (title.startIndex, 0)
        var latest: [(offset: Int, index: String.Index)?] = Array(repeating: nil, count: letters.count)
        var tightest: (start: String.Index, gap: Int)?
        _ = places.enumerated().first { ordinal, index in
            offset = tier == .letters ? ordinal : offset + title.distance(from: cursor, to: index)
            cursor = index
            let matches = positions[title[index]] ?? []
            matches.forEach { position in latest[position] = position == 0 ? (offset: offset, index: index) : latest[position - 1] }
            let opening = matches.first == last ? latest[last] : nil
            let window = opening.map { (start: $0.index, gap: offset - $0.offset - last) }
            tightest = (window?.gap ?? .max) < (tightest?.gap ?? .max) ? window : tightest
            return tightest?.gap == 0
        }
        return tightest.map { window in Hit(tier, gap: window.gap, title: tracing ? letterRanges(over: places.drop { $0 < window.start }, in: title) : RangeSet()) }
    }

    private func letterRanges(over places: some Collection<String.Index>, in title: String) -> RangeSet<String.Index> {
        var rest = places[...]
        let ranges = letters.compactMap { letter -> Range<String.Index>? in
            rest.firstIndex { title[$0] == letter }.map { position in
                let start = rest[position]
                rest = rest[rest.index(after: position)...]
                return start..<title.index(after: start)
            }
        }
        return RangeSet(ranges)
    }
}
