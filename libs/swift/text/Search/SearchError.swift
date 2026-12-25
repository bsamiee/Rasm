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
        func listed(_ names: [String], limit: Int) -> String {
            let shown = names.prefix(max(0, limit))
            return (shown + (names.count > shown.count ? ["\(names.count - shown.count) more"] : [])).formatted(.list(type: .and).locale(locale))
        }
        switch query?.trimmingCharacters(in: .whitespacesAndNewlines) {
        case nil, "": return candidates.isEmpty ? refusal : "\(refusal), candidates: \(listed(candidates, limit: candidateLimit))"
        case let text?:
            let matcher = SearchMatcher(text, locale: locale)
            let spelled = matcher.ranked(candidates) { SearchableCandidate(title: $0) }
            let nearest = spelled.isEmpty ? misspellings(of: text.lowercased()) : spelled
            return switch (nearest.count, candidates.count) {
            case (_, 0): "\(refusal) matching \(text)"
            case (1..., _): "\(refusal) matching \(text), nearest: \(listed(nearest, limit: nearestLimit))"
            case (_, let count) where count <= nearestLimit: "\(refusal) matching \(text), candidates: \(listed(candidates, limit: candidateLimit))"
            case (_, let count): "\(refusal) matching \(text), none of \(count) candidates is near"
            }
        }
    }

    private func misspellings(of text: String) -> [String] {
        let limit = text.count / 2
        let near = candidates.compactMap { name -> (name: String, edits: Int)? in
            let edits = abs(name.count - text.count) > limit ? limit + 1 : text.difference(from: name.lowercased()).count
            return edits <= limit ? (name, edits) : nil
        }
        return near.sorted { left, right in left.edits < right.edits }.map(\.name)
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
