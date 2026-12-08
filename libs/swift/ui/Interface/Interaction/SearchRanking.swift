public import Foundation
internal import HeapModule

// --- [OPERATIONS] ------------------------------------------------------------------------

public enum SearchRanking: Sendable {
    // --- [RESULTS]

    private struct Ranked<Value>: Comparable {
        let entry: Value
        let score: Double
        let ordinal: Int

        static func == (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.ordinal) == (rhs.score, rhs.ordinal) }
        static func < (lhs: Self, rhs: Self) -> Bool { (lhs.score, lhs.ordinal) < (rhs.score, rhs.ordinal) }
    }

    public static func results<Data: Sequence>(
        in data: Data,
        query: String,
        limit: Int? = nil,
        score: (Data.Element, String) -> Double?,
    ) -> [Data.Element] {
        let query = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return ranked(data, limit: limit) { score($0, query) }
    }

    static func ranked<Data: Sequence>(
        _ data: Data,
        limit: Int?,
        score: (Data.Element) -> Double?,
    ) -> [Data.Element] {
        guard let limit else {
            return data.compactMap { entry -> (entry: Data.Element, score: Double)? in
                guard let value = score(entry), value.isFinite else { return nil }
                return (entry, value)
            }
            .sorted { left, right in left.score < right.score }
            .map(\.entry)
        }
        guard limit > 0 else { return [] }
        var best = Heap<Ranked<Data.Element>>()
        for (ordinal, entry) in data.enumerated() {
            guard let value = score(entry), value.isFinite else { continue }
            let hit = Ranked(entry: entry, score: value, ordinal: ordinal)
            if best.count < limit {
                best.insert(hit)
            } else if let last = best.max, hit < last {
                _ = best.replaceMax(with: hit)
            }
        }
        return best.unordered.sorted().map(\.entry)
    }

    // --- [MATCHING]

    public static func score(
        _ query: String,
        title: String,
        keywords: [String] = [],
        locale: Locale = .current,
    ) -> Double? {
        Matcher(query, locale: locale).score(title: title, keywords: keywords)
    }

    struct Matcher {
        private struct Evidence {
            var title = RangeSet<String.Index>()
            var subtitle = RangeSet<String.Index>()
            var normalizedSubtitle: String?
        }

        private static let foldingOptions: String.CompareOptions = [.caseInsensitive, .diacriticInsensitive, .widthInsensitive]
        private let locale: Locale
        private let needle: String
        private let tokens: [Substring]
        private let letters: [Character]
        private let positions: [Character: [Int]]

        init(_ query: some StringProtocol, locale: Locale) {
            self.locale = locale
            needle = Self.normalized(query, locale: locale)
            tokens = needle.split(separator: " ")
            letters = Array(tokens.joined())
            let characters = letters
            positions = Dictionary(grouping: characters.indices.reversed()) { characters[$0] }
        }

        var isEmpty: Bool { tokens.isEmpty }

        func ranked<Data: Sequence>(
            _ data: Data,
            limit: Int?,
            candidate: (Data.Element) -> (title: String, keywords: [String], subtitle: String?)?,
        ) -> [Data.Element] {
            var starts: [Int?] = []
            return SearchRanking.ranked(data, limit: limit) { entry in
                guard let fields = candidate(entry) else { return nil }
                return score(title: fields.title, keywords: fields.keywords, subtitle: fields.subtitle, starts: &starts)
            }
        }

        func score(title: String, keywords: [String], subtitle: String? = nil) -> Double? {
            var starts: [Int?] = []
            return score(title: title, keywords: keywords, subtitle: subtitle, starts: &starts)
        }

        private func score(title: String, keywords: [String], subtitle: String?, starts: inout [Int?]) -> Double? {
            guard !isEmpty else { return 0 }
            var evidence: Evidence?
            return matching(in: Self.normalized(title, locale: locale), keywords: keywords, subtitle: subtitle, starts: &starts, evidence: &evidence)
        }

        func emphasis(title: String, keywords: [String], subtitle: String?) -> (title: [Range<String.Index>], subtitle: [Range<String.Index>]) {
            guard !isEmpty else { return ([], []) }
            let haystack = Self.normalized(title, locale: locale)
            var starts: [Int?] = []
            var evidence: Evidence? = Evidence()
            guard matching(in: haystack, keywords: keywords, subtitle: subtitle, starts: &starts, evidence: &evidence) != nil, let evidence else {
                return ([], [])
            }
            let titleRanges = originalRanges(evidence.title, normalized: haystack, in: title)
            let subtitleRanges =
                if let subtitle, let normalized = evidence.normalizedSubtitle {
                    originalRanges(evidence.subtitle, normalized: normalized, in: subtitle)
                } else {
                    [Range<String.Index>]()
                }
            return (titleRanges, subtitleRanges)
        }

        private func matching(in haystack: String, keywords: [String], subtitle: String?, starts: inout [Int?], evidence: inout Evidence?) -> Double? {
            if haystack == needle {
                evidence?.title.insert(contentsOf: haystack.startIndex..<haystack.endIndex)
                return 0
            }
            if haystack.hasPrefix(needle) {
                evidence?.title.insert(contentsOf: haystack.startIndex..<haystack.index(haystack.startIndex, offsetBy: needle.count))
                return 1
            }
            if let range = haystack.range(of: needle) {
                evidence?.title.insert(contentsOf: range)
                return 2
            }

            let titleSuffixes = Self.wordSuffixes(in: haystack)
            var titleRanges = RangeSet<String.Index>()
            var unmatched = tokens.filter { token in
                guard let match = Self.wordMatch(token, in: titleSuffixes) else { return true }
                if evidence != nil { titleRanges.insert(contentsOf: match.startIndex..<match.prefix(token.count).endIndex) }
                return false
            }
            if unmatched.isEmpty {
                evidence?.title = titleRanges
                return 2
            }
            if let window = matchingWindow(in: haystack, starts: &starts) {
                if evidence != nil { evidence?.title = subsequenceRanges(in: haystack, window: window) }
                let gap = Double(window.count - letters.count)
                return 3 + gap / (gap + 1)
            }

            evidence?.title = titleRanges
            for keyword in keywords {
                let suffixes = Self.wordSuffixes(in: Self.normalized(keyword, locale: locale))
                unmatched.removeAll { Self.wordMatch($0, in: suffixes) != nil }
                if unmatched.isEmpty { return 4 }
            }
            guard let subtitle else { return nil }
            let normalizedSubtitle = Self.normalized(subtitle, locale: locale)
            evidence?.normalizedSubtitle = normalizedSubtitle
            let subtitleSuffixes = Self.wordSuffixes(in: normalizedSubtitle)
            for token in unmatched {
                guard let match = Self.wordMatch(token, in: subtitleSuffixes) else { return nil }
                evidence?.subtitle.insert(contentsOf: match.startIndex..<match.prefix(token.count).endIndex)
            }
            return 5
        }

        private static func normalized(_ text: some StringProtocol, locale: Locale) -> String {
            text.folding(options: foldingOptions, locale: locale)
                .split(whereSeparator: \.isWhitespace)
                .joined(separator: " ")
        }

        private static func wordSuffixes(in text: String) -> [Substring] {
            zip(text, text.indices.dropFirst()).reduce(into: [text[...]]) { suffixes, boundary in
                let (previous, index) = boundary
                if !previous.isLetter, !previous.isNumber { suffixes.append(text[index...]) }
            }
        }

        private static func wordMatch(_ token: Substring, in suffixes: [Substring]) -> Substring? {
            suffixes.first { suffix in suffix.hasPrefix(token) }
        }

        private func matchingWindow(in title: String, starts: inout [Int?]) -> Range<Int>? {
            let last = letters.count - 1
            if starts.isEmpty {
                starts = [Int?](repeating: nil, count: letters.count)
            } else {
                for index in starts.indices { starts[index] = nil }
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
            var ranges = RangeSet<String.Index>()
            var matched = letters.startIndex
            for index in title[start...].indices where title[index] == letters[matched] {
                ranges.insert(contentsOf: index..<title.index(after: index))
                matched += 1
                if matched == letters.endIndex { break }
            }
            return ranges
        }

        private func originalRanges(_ matches: RangeSet<String.Index>, normalized: String, in text: String) -> [Range<String.Index>] {
            guard !matches.isEmpty else { return [] }
            let utf16 = normalized.utf16
            var previous: (index: String.Index, offset: Int) = (utf16.startIndex, 0)
            let spans = matches.ranges.map { range -> Range<Int> in
                let lower = previous.offset + utf16.distance(from: previous.index, to: range.lowerBound)
                let upper = lower + utf16.distance(from: range.lowerBound, to: range.upperBound)
                previous = (range.upperBound, upper)
                return lower..<upper
            }
            var pending = spans[...]
            var offset = 0
            var whitespace: String.Index?
            var result = RangeSet<String.Index>()
            for start in text.indices {
                let end = text.index(after: start)
                let folded = text[start..<end].folding(options: Self.foldingOptions, locale: locale)
                for character in folded {
                    if character.isWhitespace {
                        if offset > 0, whitespace == nil { whitespace = start }
                        continue
                    }
                    if let space = whitespace {
                        if pending.first?.contains(offset) == true { result.insert(contentsOf: space..<start) }
                        offset += 1
                        whitespace = nil
                    }
                    let next = offset + character.utf16.count
                    while let span = pending.first, span.upperBound <= offset { pending = pending.dropFirst() }
                    if let span = pending.first, span.lowerBound < next { result.insert(contentsOf: start..<end) }
                    offset = next
                }
                if pending.isEmpty { break }
            }
            return Array(result.ranges)
        }
    }
}
