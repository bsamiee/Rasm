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
        return ordered(entries, limit: limit) { entry in candidate(entry).flatMap { isEmpty ? 0 : hit(in: $0, breaker: breaker)?.distance } }
    }

    func ordered<Entry>(_ entries: some Sequence<Entry>, limit: Int?, distance: (Entry) -> Double?) -> [Entry] {
        switch limit {
        case let count? where count <= 0: []
        case _ where isEmpty: withoutActuallyEscaping(distance) { distance in Array(entries.lazy.filter { distance($0) != nil }.prefix(limit ?? .max)) }
        default: Self.select(entries, limit: limit, distance: distance).entries
        }
    }

    static func select<Entry>(_ entries: some Sequence<Entry>, limit: Int?, distance: (Entry) -> Double?) -> (entries: [Entry], count: Int) {
        let hits = entries.compactMap { entry in distance(entry).flatMap { $0.isFinite ? (entry: entry, distance: $0) : nil } }
        let nearest = hits.min(count: max(0, limit ?? hits.count)) { first, second in first.distance < second.distance }
        return (nearest.map(\.entry), hits.count)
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
        isEmpty
            ? Hit(.title)
            : hit(
                in: candidate.title.text, starts: { candidate.title.starts }, letters: { candidate.titleLetters }, keywords: candidate.keywords.indices,
                keyword: { index, _ in candidate.keywords[index] }, subtitle: { _ in candidate.subtitle }, tracing: false)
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
        func field(_ text: String, isSplit: Bool) -> FoldedCandidate.Field { isSplit ? breaker.field(text) : FoldedCandidate.Field(text: text, starts: []) }
        return hit(
            in: title, starts: { heading.starts }, letters: { LetterSet(title) }, keywords: candidate.keywords.indices,
            keyword: { index, isSplit in field(folding.folded(candidate.keywords[index]), isSplit: isSplit) }, subtitle: { isSplit in subtitle().map { text in field(text, isSplit: isSplit) } },
            tracing: tracing)
    }

    private func hit(
        in title: String, starts: () -> [String.Index], letters: () -> LetterSet, keywords: Range<Int>, keyword: (Int, _ isSplit: Bool) -> FoldedCandidate.Field,
        subtitle: (_ isSplit: Bool) -> FoldedCandidate.Field?, tracing: Bool
    ) -> Hit? {
        nearestPhrase(in: title, starts: starts, tracing: tracing)
            ?? (words.isEmpty
                ? phrase(beside: keywords, keyword: { keyword($0, false).text }, subtitle: { subtitle(false)?.text }, tracing: tracing)
                : spread(
                    over: FoldedCandidate.Field(text: title, starts: starts()), titleLetters: letters, keywords: keywords, keyword: { keyword($0, true) }, subtitle: { subtitle(true) },
                    tracing: tracing))
    }

    private func nearestPhrase(in title: String, starts: () -> [String.Index], tracing: Bool) -> Hit? {
        title.firstRange(of: phrase).map { first in
            let occurrences = sequence(first: first) { range in title[range.lowerBound...].dropFirst().firstRange(of: phrase) }
            var best = (tier: Tier.inside, range: first)
            let decisive = occurrences.firstNonNil { range -> (tier: Tier, range: Range<String.Index>)? in
                let current = tier(of: range, in: title, starts: starts)
                best = current.rawValue < best.tier.rawValue ? (current, range) : best
                return current.rawValue < Tier.wordStart.rawValue ? best : nil
            }
            let (quality, range) = decisive ?? best
            return tracing ? Hit(quality, title: RangeSet(range)) : Hit(quality)
        }
    }

    private func tier(of range: Range<String.Index>, in title: String, starts: () -> [String.Index]) -> Tier {
        switch (title[..<range.lowerBound].last?.isWordPart, title[range.upperBound...].first?.isWordPart) {
        case (nil, nil): .title
        case (nil, let continues?): continues ? .opening : .openingWord
        case (true, _): !title[range.lowerBound].isASCII && isStart(range.lowerBound, among: starts()) ? .wordStart : .inside
        case (false, let continues): continues == true ? .wordStart : .word
        }
    }

    private func isStart(_ index: String.Index, among starts: [String.Index]) -> Bool {
        let position = starts.partitioningIndex { $0 >= index }
        return position < starts.endIndex && starts[position] == index
    }

    private func phrase(beside keywords: Range<Int>, keyword: (Int) -> String, subtitle: () -> String?, tracing: Bool) -> Hit? {
        keywords.firstNonNil { keyword($0).firstRange(of: phrase) }.map { _ in Hit(.keywords) }
            ?? subtitle()?.firstRange(of: phrase).map { tracing ? Hit(.subtitle, subtitle: RangeSet($0)) : Hit(.subtitle) }
    }

    private func spread(
        over field: FoldedCandidate.Field, titleLetters: () -> LetterSet, keywords: Range<Int>, keyword: (Int) -> FoldedCandidate.Field, subtitle: () -> FoldedCandidate.Field?, tracing: Bool
    ) -> Hit? {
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
            ?? keywords.firstNonNil { index -> Hit? in
                _ = consume(keyword(index), tracing: false)
                return settled(as: .keywords)
            }
        let spelled = named ?? (letters.isEmpty || !admits(titleLetters()) ? nil : nearestLetters(in: field, tracing: tracing))
        return spelled
            ?? subtitle().flatMap { field -> Hit? in
                let ranges = consume(field, tracing: tracing)
                return settled(as: .subtitle, subtitle: ranges)
            }
    }

    private func nearestLetters(in field: FoldedCandidate.Field, tracing: Bool) -> Hit? {
        func hit(_ tier: Tier, in window: (start: String.Index, gap: Int), over places: some Collection<String.Index>) -> Hit {
            Hit(tier, gap: window.gap, title: tracing ? letterRanges(over: places.drop { $0 < window.start }, in: field.text) : RangeSet())
        }
        let initials = field.starts.count < letters.count ? nil : tightestWindow(in: field.text, where: { index in isStart(index, among: field.starts) })
        return initials.map { hit(.initials, in: $0, over: field.starts) } ?? tightestWindow(in: field.text, where: { _ in true }).map { hit(.letters, in: $0, over: field.text.indices) }
    }

    private func tightestWindow(in title: String, where isPlace: (String.Index) -> Bool) -> (start: String.Index, gap: Int)? {
        let last = letters.count - 1
        var latest: [(offset: Int, index: String.Index)?] = Array(repeating: nil, count: letters.count)
        var tightest: (start: String.Index, gap: Int)?
        let adjacent = title.indices.enumerated().firstNonNil { offset, index -> (start: String.Index, gap: Int)? in
            let matches: [Int] = positions[title[index]].flatMap { isPlace(index) ? $0 : nil } ?? []
            let place: (offset: Int, index: String.Index)? = (offset, index)
            matches.forEach { position in latest[position] = position == 0 ? place : latest[position - 1] }
            let opening: (offset: Int, index: String.Index)? = matches.first == last ? latest[last] : nil
            let window: (start: String.Index, gap: Int)? = opening.map { opening in (start: opening.index, gap: offset - opening.offset - last) }
            let isTighter: Bool = window.map { window in tightest.map { window.gap < $0.gap } ?? true } ?? false
            tightest = isTighter ? window : tightest
            return window?.gap == 0 ? window : nil
        }
        return adjacent ?? tightest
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
