public import CasePaths
public import Encoding
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public struct SearchError: CustomNSError, Equatable, LocalizedError, RepresentativeError {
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

    public let reason: Reason
    public let subject: String
    public let query: String?
    public let candidates: [String]
    public let nearestLimit: Int
    public let candidateLimit: Int

    public init(subject: String, reason: Reason = .missing, query: String? = nil, candidates: [String] = [], nearestLimit: Int = 8, candidateLimit: Int = 100) {
        (self.subject, self.reason, self.query, self.candidates) = (subject, reason, query, candidates)
        (self.nearestLimit, self.candidateLimit) = (max(0, nearestLimit), max(0, candidateLimit))
    }

    public static var errorDomain: String { "SearchError" }

    public var errorDescription: String? {
        let locale = Locale(identifier: "en")
        let refusal = "\(reason == .missing ? "No" : "Multiple") \(subject)"
        func listed(_ names: [String], limit: Int) -> String { (names.prefix(limit) + (names.count > limit ? ["\(names.count - limit) more"] : [])).formatted(.list(type: .and).locale(locale)) }
        switch query?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil, "": return candidates.isEmpty ? refusal : "\(refusal), candidates: \(listed(candidates, limit: candidateLimit))"
        case let text?:
            let matcher = SearchMatcher(text, locale: locale)
            let nearest = SearchMatcher.ranked(candidates) { matcher.score(title: $0) }
            return switch (nearest.count, candidates.count) {
            case (_, 0): "\(refusal) matching \(text)"
            case (1..., _): "\(refusal) matching \(text), nearest: \(listed(nearest, limit: nearestLimit))"
            case (_, ...nearestLimit): "\(refusal) matching \(text), candidates: \(listed(candidates, limit: candidateLimit))"
            case (_, let count): "\(refusal) matching \(text), none of \(count) candidates is near"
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

    public static func single<Match>(_ matches: [Match], subject: String, query: String?, candidates: @autoclosure () -> [String], named: (Match) -> String) -> Result<Match, Self> {
        switch (matches.first, matches.count) {
        case (.some(let match), 1): .success(match)
        case (.none, _): .failure(Self(subject: subject, reason: .missing, query: query, candidates: candidates()))
        case (.some, _): .failure(Self(subject: subject, reason: .ambiguous, query: query, candidates: matches.map(named)))
        }
    }
}
