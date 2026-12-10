public import Foundation

// --- [MODELS] --------------------------------------------------------------------------

public struct SearchMatcher: Sendable {
    // --- [TYPES]

    private struct Evidence {
        var title = RangeSet<String.Index>()
        var subtitle = RangeSet<String.Index>()
        var normalizedSubtitle: String?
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

    public func ranked<Data: Sequence>(
        _ data: Data,
        limit: Int? = nil,
        candidate: (Data.Element) -> (title: String, keywords: [String], subtitle: String?)?,
    ) -> [Data.Element] {
        var starts: [Int?] = []
        return SearchRanking.ranked(data, limit: limit) { entry in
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
        guard let evidence = match(in: haystack, keywords: keywords, subtitle: subtitle, starts: &starts, collectEvidence: true)?.evidence else {
            return ([], [])
        }
        let titleRanges = originalRanges(evidence.title, normalized: haystack, in: title)
        let subtitleRanges: [Range<String.Index>] =
            switch (subtitle, evidence.normalizedSubtitle) {
                case (let raw?, let normalized?): originalRanges(evidence.subtitle, normalized: normalized, in: raw)
                default: []
            }
        return (titleRanges, subtitleRanges)
    }

    // --- [MATCHING]

    private func score(title: String, keywords: [String], subtitle: String?, starts: inout [Int?]) -> Double? {
        guard !isEmpty else { return 0 }
        return match(in: Self.normalized(title, locale: locale), keywords: keywords, subtitle: subtitle, starts: &starts, collectEvidence: false)?.score
    }

    private func match(in haystack: String, keywords: [String], subtitle: String?, starts: inout [Int?], collectEvidence: Bool) -> (score: Double, evidence: Evidence?)? {
        directMatch(in: haystack, collectEvidence: collectEvidence)
            ?? tokenOrSubsequenceMatch(in: haystack, keywords: keywords, subtitle: subtitle, starts: &starts, collectEvidence: collectEvidence)
    }

    private func directMatch(in haystack: String, collectEvidence: Bool) -> (score: Double, evidence: Evidence?)? {
        let hit: (score: Double, range: Range<String.Index>)? =
            if haystack == needle {
                (0, haystack.startIndex..<haystack.endIndex)
            } else if haystack.hasPrefix(needle) {
                (1, haystack.startIndex..<haystack.index(haystack.startIndex, offsetBy: needle.count))
            } else if let range = haystack.range(of: needle) {
                (2, range)
            } else {
                nil
            }
        return hit.map { entry in (entry.score, collectEvidence ? Evidence(title: RangeSet(entry.range)) : nil) }
    }

    private func tokenOrSubsequenceMatch(in haystack: String, keywords: [String], subtitle: String?, starts: inout [Int?], collectEvidence: Bool) -> (score: Double, evidence: Evidence?)? {
        let titleConsumption = Self.consumeWords(tokens, in: haystack, collectRanges: collectEvidence)
        guard !titleConsumption.unmatched.isEmpty else {
            return (2, collectEvidence ? Evidence(title: titleConsumption.ranges) : nil)
        }
        return matchingWindow(in: haystack, starts: &starts).map { window in
            let gap = Double(window.count - letters.count)
            return (3 + gap / (gap + 1), collectEvidence ? Evidence(title: subsequenceRanges(in: haystack, window: window)) : nil)
        } ?? keywordOrSubtitleMatch(remaining: titleConsumption.unmatched, titleRanges: titleConsumption.ranges, keywords: keywords, subtitle: subtitle, collectEvidence: collectEvidence)
    }

    private func keywordOrSubtitleMatch(
        remaining: [Substring],
        titleRanges: RangeSet<String.Index>,
        keywords: [String],
        subtitle: String?,
        collectEvidence: Bool,
    ) -> (score: Double, evidence: Evidence?)? {
        let afterKeywords = keywords.reduce(remaining) { pending, keyword in
            pending.isEmpty ? [] : Self.consumeWords(pending, in: Self.normalized(keyword, locale: locale), collectRanges: false).unmatched
        }
        guard !afterKeywords.isEmpty else {
            return (4, collectEvidence ? Evidence(title: titleRanges) : nil)
        }
        return subtitle.flatMap { rawSubtitle in
            let normalizedSubtitle = Self.normalized(rawSubtitle, locale: locale)
            let subtitleConsumption = Self.consumeWords(afterKeywords, in: normalizedSubtitle, collectRanges: collectEvidence)
            guard subtitleConsumption.unmatched.isEmpty else { return nil }
            let evidence = collectEvidence ? Evidence(title: titleRanges, subtitle: subtitleConsumption.ranges, normalizedSubtitle: normalizedSubtitle) : nil
            return (5, evidence)
        }
    }

    private static func normalized(_ text: some StringProtocol, locale: Locale) -> String {
        text.folding(options: foldingOptions, locale: locale)
            .split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
    }

    private static func wordSuffixes(in text: String) -> [Substring] {
        [text[...]]
            + zip(text, text.indices.dropFirst()).compactMap { previous, index in
                !previous.isLetter && !previous.isNumber ? text[index...] : nil
            }
    }

    private static func consumeWords(_ tokens: [Substring], in text: String, collectRanges: Bool) -> (unmatched: [Substring], ranges: RangeSet<String.Index>) {
        let initial = (available: wordSuffixes(in: text), unmatched: [Substring](), ranges: RangeSet<String.Index>())
        let result = tokens.reduce(into: initial) { state, token in
            guard let index = state.available.firstIndex(where: { suffix in suffix.hasPrefix(token) }) else {
                state.unmatched.append(token)
                return
            }
            let match = state.available.remove(at: index)
            if collectRanges {
                state.ranges.insert(contentsOf: match.startIndex..<match.prefix(token.count).endIndex)
            }
        }
        return (result.unmatched, result.ranges)
    }

    private func matchingWindow(in title: String, starts: inout [Int?]) -> Range<Int>? {
        let last = letters.count - 1
        if starts.count == letters.count {
            for index in starts.indices { starts[index] = nil }
        } else {
            starts = [Int?](repeating: nil, count: letters.count)
        }
        var best: Range<Int>?
        for (position, character) in title.enumerated() {
            guard let indices = positions[character] else { continue }
            for index in indices {
                guard let start = index == 0 ? position : starts[index - 1] else { continue }
                starts[index] = start
                guard index == last else { continue }
                let window = start..<(position + 1)
                if window.count == letters.count { return window }
                if best.map({ previous in window.count < previous.count }) ?? true { best = window }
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
        let mapped = text.indices.reduce(into: (offset: 0, whitespace: String.Index?.none, units: [(source: Range<String.Index>, span: Range<Int>)]())) { state, start in
            let end = text.index(after: start)
            for character in text[start..<end].folding(options: Self.foldingOptions, locale: locale) {
                switch (character.isWhitespace, state.whitespace) {
                    case (true, nil) where state.offset > 0:
                        state.whitespace = start
                    case (true, _):
                        break
                    case (false, let space?):
                        state.units.append((space..<start, state.offset..<(state.offset + 1)))
                        let next = state.offset + 1 + character.utf16.count
                        state.units.append((start..<end, (state.offset + 1)..<next))
                        state.offset = next
                        state.whitespace = nil
                    case (false, nil):
                        let next = state.offset + character.utf16.count
                        state.units.append((start..<end, state.offset..<next))
                        state.offset = next
                }
            }
        }.units
        return Array(RangeSet(mapped.filter { unit in spans.contains { span in span.overlaps(unit.span) } }.map(\.source)).ranges)
    }
}
