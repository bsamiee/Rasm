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

    public let subject: String
    public var reason: Reason = .missing
    public var query: String? = nil
    public var candidates: [String] = []

    public var nearestLimit = 8
    public var candidateLimit = 100

    public static var errorDomain: String { "SearchError" }

    public var errorDescription: String? {
        let locale = Locale(identifier: "en")
        let refusal = "\(reason == .missing ? "No" : "More than one") \(subject)"
        let text = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let message = text.isEmpty ? refusal : "\(refusal) matching \(text)"
        func listed(_ names: [String], of total: Int) -> String {
            let remaining = total - names.count
            return (remaining > 0 ? names + ["\(remaining) more"] : names).formatted(.list(type: .and).locale(locale))
        }
        var alternatives: String { "\(message), candidates: \(listed(Array(candidates.prefix(max(0, candidateLimit))), of: candidates.count))" }
        switch candidates.count {
        case 0: return message
        case _ where text.isEmpty: return alternatives
        default:
            let nearest = suggestions(for: text, locale: locale)
            return switch nearest.count {
            case 1...: "\(message), nearest: \(listed(nearest.entries, of: nearest.count))"
            case _ where candidates.count <= nearestLimit: alternatives
            default: "\(message), none of \(candidates.count) candidates is near"
            }
        }
    }

    public static func single<Match>(_ matches: some Collection<Match>, subject: String, query: String?, candidates: @autoclosure () -> [String], named: (Match) -> String) -> Result<Match, Self> {
        switch matches.first {
        case nil: .failure(Self(subject: subject, query: query, candidates: candidates()))
        case let match? where matches.dropFirst().isEmpty: .success(match)
        case .some: .failure(Self(subject: subject, reason: .ambiguous, query: query, candidates: matches.map(named)))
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

    private func suggestions(for text: String, locale: Locale) -> (entries: [String], count: Int) {
        let matcher = SearchMatcher(text, locale: locale)
        lazy var breaker = WordBreaker(locale: matcher.folding.locale)
        let spelled =
            matcher.isEmpty
            ? (entries: Array(candidates.prefix(max(0, nearestLimit))), count: candidates.count)
            : SearchMatcher.select(candidates, limit: nearestLimit) { matcher.hit(in: SearchableCandidate(title: $0), breaker: breaker)?.distance }
        return spelled.count == 0 ? misspellings(of: text.lowercased()) : spelled
    }

    private func misspellings(of text: String) -> (entries: [String], count: Int) {
        let count = text.count
        let budget = count / 2
        return SearchMatcher.select(candidates, limit: nearestLimit) { name in
            let candidate = name.lowercased()
            let edits = abs(candidate.count - count) <= budget ? text.difference(from: candidate).count : .max
            return edits <= budget ? Double(edits) : nil
        }
    }
}
