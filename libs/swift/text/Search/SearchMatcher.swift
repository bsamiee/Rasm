internal import Algorithms
public import Foundation
internal import MemberwiseInit
internal import NaturalLanguage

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
        public let score: Double
        public let title: [Range<String.Index>]
        public let subtitle: [Range<String.Index>]
    }

    private let locale: Locale
    private let matching: Matching
    private let folding: String.CompareOptions
    private let phrase: String
    private let words: [Substring]
    private let letters: [Character]
    private let positions: [Character: [Int]]

    public init(_ query: some StringProtocol, locale: Locale = .current, matching: Matching = .fuzzy, folding: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]) {
        (self.locale, self.matching, self.folding) = (locale, matching, folding)
        phrase = query.normalized(by: folding, in: locale)
        words = phrase.split(separator: " ").sorted { $0.count > $1.count }
        letters = matching == .fuzzy ? phrase.filter { $0 != " " } : []
        positions = Dictionary(grouping: letters.indices.reversed()) { [letters] in letters[$0] }
    }

    public var isEmpty: Bool { phrase.isEmpty }

    // --- [RANKING]

    public static func ranked<Entry>(_ data: some Sequence<Entry>, limit: Int? = nil, score: (Entry) -> Double?) -> [Entry] {
        withoutActuallyEscaping(score) { score in
            let hits = data.enumerated().lazy.compactMap { offset, entry in score(entry).flatMap { $0.isFinite ? (entry: entry, score: $0, offset: offset) : nil } }
            func precedes(_ left: (entry: Entry, score: Double, offset: Int), _ right: (entry: Entry, score: Double, offset: Int)) -> Bool { (left.score, left.offset) < (right.score, right.offset) }
            return (limit.map { hits.min(count: max(0, $0), sortedBy: precedes) } ?? hits.sorted(by: precedes)).map(\.entry)
        }
    }

    public func ranked<Entry>(_ data: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [Entry] {
        Self.ranked(data, limit: limit) { entry in candidate(entry).flatMap { score(title: $0.title, keywords: $0.keywords, subtitle: $0.subtitle) } }
    }

    public func rankedMatches<Entry>(_ data: some Sequence<Entry>, limit: Int? = nil, candidate: (Entry) -> SearchableCandidate?) -> [(entry: Entry, match: Match)] {
        ranked(data.compactMap { entry in candidate(entry).map { fields in (entry: entry, fields: fields) } }, limit: limit) { found in found.fields }.compactMap { found in
            match(found.fields).map { match in (found.entry, match) }
        }
    }

    // --- [MATCHING]

    public func match(_ candidate: SearchableCandidate) -> Match? {
        let (title, titleOrigins) = traced(candidate.title)
        let (subtitle, subtitleOrigins) = candidate.subtitle.map(traced) ?? ("", [])
        func sources(of ranges: RangeSet<String.Index>, in value: String, _ origins: [Range<String.Index>]) -> [Range<String.Index>] {
            let scalars = value.unicodeScalars
            let matched = ranges.ranges.flatMap { range in
                origins.dropFirst(scalars.distance(from: scalars.startIndex, to: range.lowerBound)).prefix(scalars.distance(from: range.lowerBound, to: range.upperBound))
            }
            return Array(RangeSet(matched).ranges)
        }
        return evaluate(title, candidate.keywords, subtitle).map { found in
            Match(score: found.score, title: sources(of: found.title, in: title, titleOrigins), subtitle: sources(of: found.subtitle, in: subtitle, subtitleOrigins))
        }
    }

    public func score(title: String, keywords: [String] = [], subtitle: String? = nil) -> Double? {
        evaluate(title.normalized(by: folding, in: locale), keywords, subtitle?.normalized(by: folding, in: locale) ?? "")?.score
    }

    private func traced(_ source: String) -> (value: String, origins: [Range<String.Index>]) {
        let units = source.trimming(while: \.isWhitespace).chunked { $0.isWhitespace && $1.isWhitespace }.map { unit in
            (text: unit.first?.isWhitespace == true ? " " : unit.folding(options: folding, locale: locale), source: unit.startIndex..<unit.endIndex)
        }
        return (units.map(\.text).joined(), units.flatMap { unit in repeatElement(unit.source, count: unit.text.unicodeScalars.count) })
    }

    private func evaluate(_ title: String, _ keywords: [String], _ subtitle: @autoclosure () -> String) -> (score: Double, title: RangeSet<String.Index>, subtitle: RangeSet<String.Index>)? {
        switch (isEmpty, title == phrase ? title.startIndex..<title.endIndex : title.range(of: phrase)) {
        case (true, _): return (0, RangeSet(), RangeSet())
        case (false, let found?): return (found.lowerBound > title.startIndex ? 2 : found.upperBound < title.endIndex ? 1 : 0, RangeSet(found), RangeSet())
        case (false, nil):
            let inTitle = words.count == 1 || matching == .phrase ? (pending: words, ranges: RangeSet()) : consume(words, in: title)
            switch (inTitle.pending.isEmpty, inTitle.pending.isEmpty ? nil : tightestWindow(in: title)) {
            case (true, _): return (2, inTitle.ranges, RangeSet())
            case (false, let window?):
                let gap = Double(window.count - letters.count)
                return (3 + gap / (gap + 1), letterRanges(in: title, window: window), RangeSet())
            case (false, nil):
                let beside = keywords.reduce(inTitle.pending) { pending, keyword in pending.isEmpty ? pending : consume(pending, in: keyword.normalized(by: folding, in: locale)).pending }
                let inSubtitle = beside.isEmpty ? nil : consume(beside, in: subtitle())
                return switch inSubtitle {
                case nil: (4, inTitle.ranges, RangeSet())
                case let found? where found.pending.isEmpty: (5, inTitle.ranges, found.ranges)
                case .some: nil
                }
            }
        }
    }

    private func consume(_ words: [Substring], in text: String) -> (pending: [Substring], ranges: RangeSet<String.Index>) {
        switch matching {
        case .phrase: return text.range(of: phrase).map { ([], RangeSet($0)) } ?? (words, RangeSet())
        case .words, .fuzzy:
            let taken = words.reduce(into: (starts: words.isEmpty ? [] : wordStarts(in: text), pending: [Substring](), ranges: RangeSet<String.Index>())) { state, word in
                switch state.starts.firstIndex(where: { text[$0...].hasPrefix(word) }) {
                case let position?:
                    let start = state.starts.remove(at: position)
                    state.ranges.insert(contentsOf: start..<text[start...].prefix(word.count).endIndex)
                case nil: state.pending.append(word)
                }
            }
            return (taken.pending, taken.ranges)
        }
    }

    private func wordStarts(in text: String) -> [String.Index] {
        let boundaries = chain(CollectionOfOne(text.startIndex), text.indices.lazy.filter { !text[$0].isLetter && !text[$0].isNumber }.map { text.index(after: $0) }).filter { $0 < text.endIndex }
        func lexical() -> [String.Index] {
            let tokenizer = NLTokenizer(unit: .word)
            tokenizer.string = text
            return tokenizer.tokens(for: text.startIndex..<text.endIndex).map(\.lowerBound)
        }
        return text.utf8.allSatisfy { $0 < 128 } ? boundaries : chain(boundaries, lexical()).uniqued().sorted()
    }

    private func tightestWindow(in title: String) -> Range<Int>? {
        let initial = (starts: [Int?](repeating: nil, count: letters.count), best: Range<Int>?.none)
        return letters.isEmpty || letters.count > title.utf8.count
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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension StringProtocol {
    fileprivate func normalized(by folding: String.CompareOptions, in locale: Locale) -> String {
        self.folding(options: folding, locale: locale).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}
