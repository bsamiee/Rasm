private import Algorithms
internal import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SearchableCandidate: Equatable, Sendable {
    public let title: String
    @Init(default: []) public let keywords: [String]
    @Init(default: nil) public let subtitle: String?

    public static func == (lhs: Self, rhs: Self) -> Bool {
        UTF8Key(lhs.title) == UTF8Key(rhs.title) && lhs.subtitle.map(UTF8Key.init) == rhs.subtitle.map(UTF8Key.init)
            && lhs.keywords.elementsEqual(rhs.keywords) { left, right in UTF8Key(left) == UTF8Key(right) }
    }
}

public struct SearchMatcher: Hashable, Sendable {
    public enum Matching: Hashable, Sendable {
        case phrase
        case words
        case fuzzy
    }

    public struct Match: Equatable, Sendable {
        public let distance: Double
        public let title: [Range<String.Index>]
        public let subtitle: [Range<String.Index>]
    }

    private enum Tier: Int {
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

        var distance: Double { Double(rawValue) }
    }

    private struct Hit {
        let distance: Double
        let title: RangeSet<String.Index>
        let subtitle: RangeSet<String.Index>

        init(_ tier: Tier, gap: Int = 0, title: RangeSet<String.Index> = RangeSet(), subtitle: RangeSet<String.Index> = RangeSet()) {
            let gap = Double(gap)
            (distance, self.title, self.subtitle) = (tier.distance + gap / (gap + 1), title, subtitle)
        }
    }

    public let matching: Matching
    public let folding: TextFolding
    let source: UTF8Key
    let phrase: String
    private let words: [(text: Substring, count: Int)]
    private let letters: [Character]
    private let positions: [Character: [Int]]
    private let required: LetterSet

    public init(_ query: some StringProtocol, locale: Locale = .current, matching: Matching = .fuzzy, folding: String.CompareOptions? = nil) {
        self.init(query, matching: matching, folding: TextFolding(options: folding, locale: locale))
    }

    public init(_ query: some StringProtocol, matching: Matching = .fuzzy, folding: TextFolding) {
        let source = UTF8Key(String(query))
        let phrase = folding.folded(source.text)
        let terms = matching == .phrase ? [] : phrase.terms(in: folding.locale)
        (self.source, self.matching, self.folding, self.phrase) = (source, matching, folding, phrase)
        words = terms.map { (text: $0, count: $0.count) }.sorted { first, second in first.count > second.count }
        let characters = terms.lazy.flatMap { $0 }
        letters = matching == .fuzzy ? Array(characters) : []
        positions = Dictionary(grouping: letters.indices.reversed()) { [letters] in letters[$0] }
        required = terms.isEmpty ? LetterSet(phrase) : LetterSet(characters)
    }

    public var query: String { source.text }
    public var isEmpty: Bool { phrase.isEmpty }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.matching == rhs.matching && lhs.source == rhs.source && lhs.folding == rhs.folding }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(matching)
        hasher.combine(source)
        hasher.combine(folding)
    }

    public func ranked<Entry>(_ entries: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [Entry] {
        lazy var breaker = WordBreaker(locale: folding.locale)
        return switch limit {
        case let count? where count <= 0: []
        case _ where isEmpty: withoutActuallyEscaping(candidate) { candidate in Array(entries.lazy.filter { candidate($0) != nil }.prefix(limit ?? .max)) }
        default: Self.ordered(entries, capacity: limit ?? .max) { entry, cutoff in candidate(entry).flatMap { hit(in: $0, breaker: breaker, before: cutoff)?.distance } }
        }
    }

    public func matches(_ text: String) -> Bool { withMatching { matches, _ in matches(text) } }
    public func match(_ candidate: SearchableCandidate) -> Match? { withMatching { _, match in match(candidate) } }

    public func withMatching<Value: ~Copyable, Failure: Error>(_ body: ((String) -> Bool, (SearchableCandidate) -> Match?) throws(Failure) -> Value) throws(Failure) -> Value {
        lazy var breaker = WordBreaker(locale: folding.locale)
        return try body(
            { text in isEmpty || accepts(folding.folded(text), breaker: breaker) },
            { candidate in isEmpty ? Match(distance: Tier.title.distance, title: [], subtitle: []) : match(candidate, breaker: breaker) })
    }

    static func select<Entry>(_ entries: some Sequence<Entry>, limit: Int?, distance: (Entry) -> Double?) -> (entries: [Entry], count: Int) {
        var count = 0
        let matches = ordered(entries, capacity: max(0, limit ?? .max), minimum: nil) { entry, _ in
            let score = distance(entry)
            count += score?.isFinite == true ? 1 : 0
            return score
        }
        return (matches, count)
    }

    static func ordered<Entry>(_ entries: some Sequence<Entry>, capacity: Int, minimum: Double? = 0, distance: (Entry, Double) -> Double?) -> [Entry] {
        var hits: [(entry: Entry, distance: Double)] = []
        var cutoff = capacity == 0 ? -Double.infinity : .infinity
        var exactNeeded = capacity
        func compact() -> [(entry: Entry, distance: Double)] {
            hits.sort { first, second in first.distance < second.distance }
            hits.removeLast(max(0, hits.count - capacity))
            return hits
        }
        func selected() -> [Entry] { (hits.count == capacity ? hits : compact()).map(\.entry) }
        return entries.firstNonNil { entry -> [Entry]? in
            switch distance(entry, cutoff) {
            case let score? where score.isFinite && score < cutoff:
                hits.append((entry, score))
                exactNeeded -= score == minimum ? 1 : 0
                cutoff = hits.count == capacity || hits.count - capacity == capacity ? compact().last?.distance ?? .infinity : cutoff
                return exactNeeded == 0 ? selected() : nil
            default: return nil
            }
        } ?? selected()
    }

    func admits(_ letters: LetterSet) -> Bool { letters.isSuperset(of: required) }

    private func accepts(_ title: String, breaker: WordBreaker) -> Bool {
        var rest = title[...]
        let found =
            letters.isEmpty
            ? firstPhrase(in: title) != nil
            : letters.allSatisfy { letter in
                rest = rest.drop { $0 != letter }
                return rest.popFirst() != nil
            }
        switch words.count {
        case _ where found: return true
        case 0: return false
        case 1 where !letters.isEmpty || words[0].text == phrase: return false
        default:
            var pending = words[...]
            return breaker.field(title).consume(&pending, tracing: false).complete
        }
    }

    private func hit(in candidate: SearchableCandidate, breaker: WordBreaker, before cutoff: Double) -> Hit? {
        hit(in: folding.folded(candidate.title), keywords: candidate.keywords, subtitle: candidate.subtitle.map(folding.folded), breaker: breaker, before: cutoff, tracing: false)
    }

    func distance(in title: String, breaker: WordBreaker) -> Double? {
        let letters = LetterSet(title)
        lazy var starts = breaker.field(title).starts
        return admits(letters) ? hit(in: title, starts: starts, letters: letters, keywords: EmptyCollection(), subtitle: nil, before: .infinity, tracing: false)?.distance : nil
    }

    func distance(in candidate: FoldedCandidate, before cutoff: Double) -> Double? {
        hit(in: candidate.title.text, starts: candidate.title.starts, letters: candidate.titleLetters, keywords: candidate.keywords, subtitle: candidate.subtitle, before: cutoff, tracing: false)?
            .distance
    }

    private func match(_ candidate: SearchableCandidate, breaker: WordBreaker) -> Match? {
        let title = folding.traced(candidate.title)
        lazy var subtitle = candidate.subtitle.map(folding.traced)
        return hit(in: title.folded, keywords: candidate.keywords, subtitle: subtitle?.folded, breaker: breaker, before: .infinity, tracing: true).map { found in
            Match(distance: found.distance, title: title.sources(of: found.title), subtitle: found.subtitle.isEmpty ? [] : subtitle?.sources(of: found.subtitle) ?? [])
        }
    }

    private func hit(in title: String, keywords: [String], subtitle: @autoclosure () -> String?, breaker: WordBreaker, before cutoff: Double, tracing: Bool) -> Hit? {
        lazy var starts = breaker.field(title).starts
        func field(_ text: String) -> FoldedCandidate.Field { words.isEmpty ? FoldedCandidate.Field(text: text, starts: []) : breaker.field(text) }
        let fields = keywords.lazy.map { field(folding.folded($0)) }
        return hit(in: title, starts: starts, letters: LetterSet(title), keywords: fields, subtitle: subtitle().map(field), before: cutoff, tracing: tracing)
    }

    private func hit(
        in title: String, starts: @autoclosure () -> [String.Index], letters: @autoclosure () -> LetterSet, keywords: some Sequence<FoldedCandidate.Field>,
        subtitle: @autoclosure () -> FoldedCandidate.Field?, before cutoff: Double, tracing: Bool
    ) -> Hit? {
        func beyondPhrase() -> Hit? {
            switch cutoff {
            case ...Tier.words.distance: nil
            case _ where !words.isEmpty: spread(over: .init(text: title, starts: starts()), titleLetters: letters, keywords: keywords, subtitle: subtitle, before: cutoff, tracing: tracing)
            case ...Tier.keywords.distance: nil
            case _ where keywords.contains(where: { firstPhrase(in: $0.text) != nil }): Hit(.keywords)
            case ...Tier.subtitle.distance: nil
            default: subtitle().flatMap { firstPhrase(in: $0.text) }.map { tracing ? Hit(.subtitle, subtitle: RangeSet($0)) : Hit(.subtitle) }
            }
        }
        let found: Hit? =
            switch cutoff {
            case ...Tier.title.distance: nil
            case _ where isEmpty: Hit(.title)
            case ...Tier.openingWord.distance: title == phrase ? Hit(.title) : nil
            default: nearestPhrase(in: title, starts: starts, before: cutoff, tracing: tracing) ?? beyondPhrase()
            }
        return found.flatMap { $0.distance < cutoff ? $0 : nil }
    }

    private func firstPhrase(in text: String) -> Range<String.Index>? { text.isKnownASCII && phrase.isKnownASCII ? text.utf8.firstRange(of: phrase.utf8) : text.firstRange(of: phrase) }

    private func nearestPhrase(in title: String, starts: () -> [String.Index], before cutoff: Double, tracing: Bool) -> Hit? {
        var opening: Range<String.Index>? {
            let end = title.trimmingPrefix(phrase).startIndex
            return end == title.startIndex ? nil : title.startIndex..<end
        }
        let first = cutoff <= Tier.word.distance ? opening : firstPhrase(in: title)
        return first.map { first in
            let occurrences = sequence(first: first) { range in title[range.lowerBound...].dropFirst().firstRange(of: phrase) }
            var prefix: Range<String.Index>?
            let decisive = occurrences.firstNonNil { range -> (Tier, Range<String.Index>)? in
                let current = tier(of: range, in: title, starts: starts)
                prefix = prefix ?? (current == .wordStart ? range : nil)
                return current.distance <= Tier.word.distance ? (current, range) : nil
            }
            let (quality, span) = decisive ?? prefix.map { (Tier.wordStart, $0) } ?? (.inside, first)
            return tracing ? Hit(quality, title: RangeSet(span)) : Hit(quality)
        }
    }

    private func tier(of range: Range<String.Index>, in title: String, starts: () -> [String.Index]) -> Tier {
        let start = range.lowerBound
        let end = range.upperBound
        func isBoundary(_ index: String.Index) -> Bool {
            let boundaries = starts()
            let position = boundaries.partitioningIndex { $0 >= index }
            return position < boundaries.endIndex && boundaries[position] == index
        }
        var endsWord: Bool { end == title.endIndex || !title[end].isWordPart || (title.canBreakWord(at: end) && isBoundary(end)) }
        return switch title[..<start].last {
        case nil: end == title.endIndex ? .title : endsWord ? .openingWord : .opening
        case let previous? where !previous.isWordPart: endsWord ? .word : .wordStart
        case .some where title.isKnownASCII || !isBoundary(start): .inside
        case .some where title.canBreakWord(at: start): endsWord ? .word : .wordStart
        case .some: title[start].isASCII ? .inside : .wordStart
        }
    }

    private func spread(
        over field: FoldedCandidate.Field, titleLetters: () -> LetterSet, keywords: some Sequence<FoldedCandidate.Field>, subtitle: () -> FoldedCandidate.Field?, before cutoff: Double, tracing: Bool
    ) -> Hit? {
        var pending = words[...]
        let title = field.consume(&pending, tracing: tracing)
        return switch cutoff {
        case _ where title.complete: Hit(.words, title: title.ranges)
        case ...Tier.keywords.distance: nil
        case _ where keywords.contains(where: { $0.consume(&pending, tracing: false).complete }): Hit(.keywords, title: title.ranges)
        default:
            nearestLetters(in: field, titleLetters: titleLetters, before: cutoff, tracing: tracing)
                ?? (cutoff > Tier.subtitle.distance ? subtitle() : nil).flatMap { field in
                    let detail = field.consume(&pending, tracing: tracing)
                    return detail.complete ? Hit(.subtitle, title: title.ranges, subtitle: detail.ranges) : nil
                }
        }
    }

    private func nearestLetters(in field: FoldedCandidate.Field, titleLetters: () -> LetterSet, before cutoff: Double, tracing: Bool) -> Hit? {
        switch letters.count {
        case 0: nil
        case _ where cutoff <= Tier.initials.distance || letters.count > field.text.utf8.count || !admits(titleLetters()): nil
        default:
            (field.starts.count >= letters.count ? tightestWindow(in: field.text, over: field.starts, as: .initials, tracing: tracing) : nil)
                ?? (cutoff > Tier.letters.distance ? tightestWindow(in: field.text, over: field.text.indices, as: .letters, tracing: tracing) : nil)
        }
    }

    private func tightestWindow<Places: Collection<String.Index>>(in title: String, over places: Places, as tier: Tier, tracing: Bool) -> Hit? {
        let last = letters.count - 1
        let ascii = title.isKnownASCII
        var latest: [(offset: Int, index: Places.Index)?] = Array(repeating: nil, count: letters.count)
        var (cursor, offset) = (title.startIndex, 0)
        var tightest: (start: Places.Index, gap: Int)?
        let adjacent = places.indexed().enumerated().firstNonNil { ordinal, place -> (start: Places.Index, gap: Int)? in
            let (position, index) = place
            offset = tier == .letters ? ordinal : offset + (ascii ? title.utf8.distance(from: cursor, to: index) : title.distance(from: cursor, to: index))
            cursor = index
            let matches = positions[title[index]] ?? []
            matches.forEach { query in latest[query] = query == 0 ? (offset: offset, index: position) : latest[query - 1] }
            return (matches.first == last ? latest[last] : nil).flatMap { opening in
                let gap = offset - opening.offset - last
                tightest = gap < (tightest?.gap ?? .max) ? (opening.index, gap) : tightest
                return gap == 0 ? tightest : nil
            }
        }
        return (adjacent ?? tightest).map { window in Hit(tier, gap: window.gap, title: tracing ? letterRanges(over: places[window.start...], in: title) : RangeSet()) }
    }

    private func letterRanges(over places: some Collection<String.Index>, in title: String) -> RangeSet<String.Index> {
        let indices = sequence(state: (query: letters.makeIterator(), rest: places[...])) { state in
            state.query.next().flatMap { letter in
                state.rest = state.rest.drop { title[$0] != letter }
                return state.rest.popFirst()
            }
        }
        return RangeSet(indices, within: title)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension FoldedCandidate.Field {
    fileprivate func consume(_ pending: inout ArraySlice<(text: Substring, count: Int)>, tracing: Bool) -> (complete: Bool, ranges: RangeSet<String.Index>) {
        var ranges = tracing ? RangeSet<String.Index>() : nil
        let complete = starts.contains { start in
            let suffix = text[start...]
            switch pending.firstIndex(where: { suffix.hasPrefix($0.text) }) {
            case let position?:
                let word = position == pending.startIndex ? pending.removeFirst() : pending.remove(at: position)
                ranges?.insert(contentsOf: start..<text.index(start, offsetBy: word.count))
                return pending.isEmpty
            case nil: return false
            }
        }
        return (complete, ranges ?? RangeSet())
    }
}

extension Character { fileprivate var isUncasedLetter: Bool { isLetter && !isCased } }

extension String {
    fileprivate var isKnownASCII: Bool { isContiguousUTF8 && utf8Span.isKnownASCII }

    fileprivate func canBreakWord(at index: Index) -> Bool {
        let left = self[self.index(before: index)]
        let right = self[index]
        return left.isLetter && right.isLetter && (!left.isCased || !right.isCased)
    }

    fileprivate func terms(in locale: Locale) -> [Substring] {
        switch self {
        case _ where isKnownASCII || !contains(where: \.isUncasedLetter): return split { !$0.isWordPart }
        default:
            let starts = WordBreaker(locale: locale).field(self).starts.lazy.filter { start in
                self[start].isWordPart && (start == startIndex || !self[index(before: start)].isWordPart || canBreakWord(at: start))
            }
            return chain(starts, CollectionOfOne(endIndex)).adjacentPairs().map { start, end in self[start..<end].prefix(while: \.isWordPart) }
        }
    }
}
