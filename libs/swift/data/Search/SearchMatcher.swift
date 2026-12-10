public import Foundation
internal import HeapModule

// --- [MODELS] --------------------------------------------------------------------------

public struct SearchMatcher: Sendable {
    // --- [TYPES]

    private struct Evidence {
        var title = RangeSet<String.Index>()
        var subtitle: (ranges: RangeSet<String.Index>, normalized: String)?
    }

    private enum EvidenceMode {
        case scoreOnly, collect

        func match(_ score: Double, _ evidence: @autoclosure () -> Evidence) -> (score: Double, evidence: Evidence?) {
            switch self {
                case .scoreOnly: (score, nil)
                case .collect: (score, evidence())
            }
        }
    }

    private struct Ranked<Value>: Comparable {
        let entry: Value
        let score: Double
        let ordinal: Int

        static func == (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.ordinal) == (rhs.score, rhs.ordinal) }
        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.ordinal) < (rhs.score, rhs.ordinal) }
    }

    // --- [CONSTANTS]

    private static let foldingOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]

    // --- [STATE]

    private let locale: Locale
    private let needle: String
    private let tokens: [Substring]
    private let letters: [Character]
    private let positions: [Character: [Int]]

    public init(_ query: some StringProtocol, locale: Locale = .current) {
        self.locale = locale
        needle = Self.normalized(query, locale: locale)
        tokens = needle.split(separator: " ")
        let characters = Array(tokens.joined())
        letters = characters
        positions = Dictionary(grouping: characters.indices.reversed()) { index in characters[index] }
    }

    // --- [QUERIES]

    public var isEmpty: Bool { tokens.isEmpty }

    public static func ranked<Data: Sequence>(
        _ data: Data,
        limit: Int? = nil,
        score: (Data.Element) -> Double?,
    ) -> [Data.Element] {
        func hit(_ item: (offset: Int, element: Data.Element)) -> Ranked<Data.Element>? {
            score(item.element).flatMap { value in
                value.isFinite ? Ranked(entry: item.element, score: value, ordinal: item.offset) : nil
            }
        }
        let ordered: [Ranked<Data.Element>] =
            switch limit {
                case nil:
                    data.enumerated().compactMap(hit).sorted()
                case let count? where count > 0:
                    data.enumerated().reduce(into: Heap<Ranked<Data.Element>>()) { best, item in
                        guard let entry = hit(item) else { return }
                        switch (best.count < count, best.max) {
                            case (true, _): best.insert(entry)
                            case (false, let last?) where entry < last: _ = best.replaceMax(with: entry)
                            case (false, _): break
                        }
                    }.unordered.sorted()
                default:
                    []
            }
        return ordered.map(\.entry)
    }

    public func ranked<Data: Sequence>(
        _ data: Data,
        limit: Int? = nil,
        candidate: (Data.Element) -> (title: String, keywords: [String], subtitle: String?)?,
    ) -> [Data.Element] {
        var starts: [Int?] = []
        return Self.ranked(data, limit: limit) { entry in
            candidate(entry).flatMap { fields in
                score(title: fields.title, keywords: fields.keywords, subtitle: fields.subtitle, starts: &starts)
            }
        }
    }

    public func score(title: String, keywords: [String] = [], subtitle: String? = nil) -> Double? {
        var starts: [Int?] = []
        return score(title: title, keywords: keywords, subtitle: subtitle, starts: &starts)
    }

    public func emphasis(title: String, keywords: [String] = [], subtitle: String? = nil) -> (title: [Range<String.Index>], subtitle: [Range<String.Index>]) {
        guard !isEmpty else { return ([], []) }
        let haystack = Self.normalized(title, locale: locale)
        var starts: [Int?] = []
        guard let evidence = match(in: haystack, keywords: keywords, subtitle: subtitle, starts: &starts, evidence: .collect)?.evidence else {
            return ([], [])
        }
        let titleRanges = originalRanges(evidence.title, normalized: haystack, in: title)
        let subtitleRanges: [Range<String.Index>] =
            switch (subtitle, evidence.subtitle) {
                case (let text?, let match?): originalRanges(match.ranges, normalized: match.normalized, in: text)
                default: []
            }
        return (titleRanges, subtitleRanges)
    }

    // --- [MATCHING]

    private func score(title: String, keywords: [String], subtitle: String?, starts: inout [Int?]) -> Double? {
        guard !isEmpty else { return 0 }
        return match(in: Self.normalized(title, locale: locale), keywords: keywords, subtitle: subtitle, starts: &starts, evidence: .scoreOnly)?.score
    }

    private func match(in haystack: String, keywords: [String], subtitle: String?, starts: inout [Int?], evidence mode: EvidenceMode) -> (score: Double, evidence: Evidence?)? {
        switch haystack {
            case needle:
                mode.match(0, Evidence(title: RangeSet(haystack.startIndex..<haystack.endIndex)))
            case _ where haystack.hasPrefix(needle):
                mode.match(1, Evidence(title: RangeSet(haystack.startIndex..<haystack.index(haystack.startIndex, offsetBy: needle.count))))
            default:
                haystack.range(of: needle).map { mode.match(2, Evidence(title: RangeSet($0))) }
                    ?? tokenOrSubsequenceMatch(in: haystack, keywords: keywords, subtitle: subtitle, starts: &starts, evidence: mode)
        }
    }

    private func tokenOrSubsequenceMatch(in haystack: String, keywords: [String], subtitle: String?, starts: inout [Int?], evidence mode: EvidenceMode) -> (score: Double, evidence: Evidence?)? {
        let titleConsumption = Self.consumeWords(tokens, in: haystack, evidence: mode)
        guard !titleConsumption.unmatched.isEmpty else {
            return mode.match(2, Evidence(title: titleConsumption.ranges))
        }
        return matchingWindow(in: haystack, starts: &starts).map { window in
            let gap = Double(window.count - letters.count)
            return mode.match(3 + gap / (gap + 1), Evidence(title: subsequenceRanges(in: haystack, window: window)))
        } ?? keywordOrSubtitleMatch(title: titleConsumption, keywords: keywords, subtitle: subtitle, evidence: mode)
    }

    private func keywordOrSubtitleMatch(
        title: (unmatched: [Substring], ranges: RangeSet<String.Index>),
        keywords: [String],
        subtitle: String?,
        evidence mode: EvidenceMode,
    ) -> (score: Double, evidence: Evidence?)? {
        let afterKeywords = keywords.reduce(title.unmatched) { pending, keyword in
            pending.isEmpty ? [] : Self.consumeWords(pending, in: Self.normalized(keyword, locale: locale), evidence: .scoreOnly).unmatched
        }
        guard !afterKeywords.isEmpty else {
            return mode.match(4, Evidence(title: title.ranges))
        }
        return subtitle.flatMap { text in
            let normalizedSubtitle = Self.normalized(text, locale: locale)
            let subtitleConsumption = Self.consumeWords(afterKeywords, in: normalizedSubtitle, evidence: mode)
            guard subtitleConsumption.unmatched.isEmpty else { return nil }
            return mode.match(5, Evidence(title: title.ranges, subtitle: (subtitleConsumption.ranges, normalizedSubtitle)))
        }
    }

    private static func normalized(_ text: some StringProtocol, locale: Locale) -> String {
        text.folding(options: foldingOptions, locale: locale)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func consumeWords(_ tokens: [Substring], in text: String, evidence mode: EvidenceMode) -> (unmatched: [Substring], ranges: RangeSet<String.Index>) {
        let suffixes =
            [text[...]]
            + zip(text, text.indices.dropFirst()).compactMap { previous, index in
                !previous.isLetter && !previous.isNumber ? text[index...] : nil
            }
        let initial = (available: suffixes, unmatched: [Substring](), ranges: RangeSet<String.Index>())
        let result = tokens.reduce(into: initial) { state, token in
            guard let index = state.available.firstIndex(where: { suffix in suffix.hasPrefix(token) }) else {
                state.unmatched.append(token)
                return
            }
            let match = state.available.remove(at: index)
            switch mode {
                case .scoreOnly: break
                case .collect: state.ranges.insert(contentsOf: match.startIndex..<match.prefix(token.count).endIndex)
            }
        }
        return (result.unmatched, result.ranges)
    }

    private func matchingWindow(in title: String, starts: inout [Int?]) -> Range<Int>? {
        let last = letters.count - 1
        starts.replaceSubrange(starts.indices, with: repeatElement(nil, count: letters.count))
        var best: Range<Int>?
        for (position, character) in title.enumerated() {
            for index in positions[character] ?? [] {
                guard let start = index == 0 ? position : starts[index - 1] else { continue }
                starts[index] = start
                guard index == last else { continue }
                let window = start..<(position + 1)
                guard window.count != letters.count else { return window }
                best = best.map { prior in prior.count <= window.count ? prior : window } ?? window
            }
        }
        return best
    }

    private func subsequenceRanges(in title: String, window: Range<Int>) -> RangeSet<String.Index> {
        let start = title.index(title.startIndex, offsetBy: window.lowerBound)
        let end = title.index(start, offsetBy: window.count)
        return title[start..<end].indices.reduce(into: (matched: letters.startIndex, ranges: RangeSet<String.Index>())) { state, index in
            guard state.matched < letters.endIndex, title[index] == letters[state.matched] else { return }
            state.ranges.insert(contentsOf: index..<title.index(after: index))
            state.matched += 1
        }.ranges
    }

    private func originalRanges(_ matches: RangeSet<String.Index>, normalized: String, in text: String) -> [Range<String.Index>] {
        guard !matches.isEmpty else { return [] }
        let utf16 = normalized.utf16
        let spans: [Range<Int>] = matches.ranges.reduce(into: (previous: (index: utf16.startIndex, offset: 0), spans: [Range<Int>]())) { state, range in
            let lower = state.previous.offset + utf16.distance(from: state.previous.index, to: range.lowerBound)
            let upper = lower + utf16.distance(from: range.lowerBound, to: range.upperBound)
            state.previous = (range.upperBound, upper)
            state.spans.append(lower..<upper)
        }.spans
        let folded = text.indices.lazy.flatMap { start in
            let source = start..<text.index(after: start)
            return text[source].folding(options: Self.foldingOptions, locale: locale).lazy.map { character in (source: source, character: character) }
        }
        let mapped = folded.reduce(into: (offset: 0, whitespace: String.Index?.none, units: [(source: Range<String.Index>, span: Range<Int>)]())) { state, unit in
            switch (unit.character.isWhitespace, state.whitespace) {
                case (true, nil) where state.offset > 0:
                    state.whitespace = unit.source.lowerBound
                case (true, _):
                    break
                case (false, let space?):
                    state.units.append((space..<unit.source.lowerBound, state.offset..<(state.offset + 1)))
                    state.offset += 1
                    state.whitespace = nil
                    fallthrough
                case (false, nil):
                    let next = state.offset + unit.character.utf16.count
                    state.units.append((unit.source, state.offset..<next))
                    state.offset = next
            }
        }.units
        return Array(RangeSet(mapped.filter { unit in spans.contains { span in span.overlaps(unit.span) } }.map(\.source)).ranges)
    }
}
