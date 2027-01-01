private import Algorithms
public import CasePaths
public import Encoding
public import Foundation
internal import MemberwiseInit

// --- [TYPES] ---------------------------------------------------------------------------

@MemberwiseInit(.public) public struct SearchError: CustomNSError, Equatable, LocalizedError, RepresentativeError {
    @CasePathable @TaggedEncodable(cases: .capitalized) public enum Reason: Equatable, Sendable {
        case missing
        case ambiguous
    }

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case reason
        case subject
        case query
        case candidates
        case message
    }

    public static let errorDomain = "SearchError"
    private static let english = Locale(languageCode: .english)

    public let subject: String
    public var reason: Reason = .missing
    public var query: String? = nil
    public var candidates: [String] = []

    public var nearestLimit = 8
    public var candidateLimit = 100

    private var refusal: (code: Int, quantifier: String) {
        switch reason {
        case .missing: (1, "No")
        case .ambiguous: (2, "More than one")
        }
    }

    public var errorCode: Int { refusal.code }
    public var nearest: (entries: [String], count: Int) { suggestions(for: trimmedQuery) }

    public var errorDescription: String? {
        let heading = "\(refusal.quantifier) \(subject)"
        let text = trimmedQuery
        let message = text.isEmpty ? heading : "\(heading) matching \(text)"
        let nearest = suggestions(for: text)
        func listed(_ names: some Collection<String>, of total: Int) -> String {
            let remaining = total - names.count
            return chain(names, remaining > 0 ? ["\(remaining) more"] : []).formatted(.list(type: .and).locale(Self.english))
        }
        return switch (nearest.count, candidates.count) {
        case (_, 0): message
        case (1..., _): "\(message), nearest: \(listed(nearest.entries, of: nearest.count))"
        case (_, let count) where text.isEmpty || count <= nearestLimit: "\(message), candidates: \(listed(candidates.prefix(max(0, candidateLimit)), of: count))"
        case (_, let count): "\(message), none of \(count) candidates is near"
        }
    }

    public static func single<Match>(_ matches: some Sequence<Match>, subject: String, query: String?, candidates: @autoclosure () -> [String], named: (Match) -> String) -> Result<Match, Self> {
        var iterator = matches.makeIterator()
        return switch iterator.next() {
        case nil: .failure(Self(subject: subject, query: query, candidates: candidates()))
        case let first?:
            switch iterator.next() {
            case nil: .success(first)
            case let second?: .failure(Self(subject: subject, reason: .ambiguous, query: query, candidates: chain([first, second], IteratorSequence(iterator)).map(named)))
            }
        }
    }

    public func encode(to encoder: any Encoder) throws(any Error) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(Self.errorDomain, forKey: .tag)
        try fields.encode(reason, forKey: .reason)
        try fields.encode(subject, forKey: .subject)
        try fields.encodeIfPresent(query, forKey: .query)
        try fields.encode(candidates, forKey: .candidates)
        try fields.encode(errorDescription, forKey: .message)
    }

    private var trimmedQuery: String { query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "" }

    private func suggestions(for text: String) -> (entries: [String], count: Int) {
        let matcher = text.isEmpty || candidates.isEmpty ? nil : SearchMatcher(text, locale: Self.english)
        switch matcher {
        case nil: return ([], 0)
        case let matcher? where matcher.isEmpty: return (Array(candidates.prefix(max(0, nearestLimit))), candidates.count)
        case let matcher?:
            let breaker = WordBreaker(locale: matcher.folding.locale)
            var misses: [String]? = []
            let matches = SearchMatcher.select(candidates, limit: nearestLimit) { name in
                let title = matcher.folding.folded(name)
                let distance = matcher.distance(in: title, breaker: breaker)
                switch distance {
                case nil: misses?.append(title)
                case .some: misses = nil
                }
                return distance
            }
            return misses.map { misspellings(of: matcher.phrase, in: $0) } ?? matches
        }
    }

    private func misspellings(of phrase: String, in titles: [String]) -> (entries: [String], count: Int) {
        let query = Array(phrase)
        let budget = query.count / 2
        var row: [Int] = []
        func differs(_ index: Int, _ character: Character) -> Bool { query[index] != character }
        func distance(to candidate: String, excess: Int) -> Double? {
            let first = zip(query.indices, candidate).first(where: differs)?.0 ?? query.endIndex
            let remaining = candidate.dropFirst(first)
            switch zip(query.indices[first...].reversed(), remaining.reversed()).first(where: differs) {
            case nil: return Double(abs(excess))
            case (let last, _)?:
                let width = last - first + 1
                let deletions = (budget + excess) / 2
                let insertions = (budget - excess) / 2
                row.replaceSubrange(row.indices, with: 0...width)
                let possible = remaining.prefix(width + excess).enumerated().allSatisfy { offset, letter in
                    let start = max(0, offset - deletions)
                    let end = min(width, offset + insertions + 1)
                    var diagonal = exchange(&row[start], with: offset < deletions ? offset + 1 : budget + 1)
                    var best = row[start]
                    (start..<end).forEach { index in
                        let cost = query[first + index] == letter ? diagonal : min(diagonal, row[index], row[index + 1]) + 1
                        diagonal = exchange(&row[index + 1], with: cost)
                        best = min(best, cost)
                    }
                    return best <= budget
                }
                return possible && row[width] <= budget ? Double(row[width]) : nil
            }
        }
        let found = SearchMatcher.select(titles.indices, limit: nearestLimit) { index in
            let candidate = titles[index]
            let excess = candidate.count - query.count
            return abs(excess) <= budget ? distance(to: candidate, excess: excess) : nil
        }
        return (found.entries.map { candidates[$0] }, found.count)
    }
}
