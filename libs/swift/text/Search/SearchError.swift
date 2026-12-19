public import CasePaths
public import Encoding
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct SearchError: CustomNSError, EncodableCause, Equatable, LocalizedError {
    public struct Limits: Equatable, Sendable {
        public let nearest: Int
        public let candidates: Int

        public init(nearest: Int = 8, candidates: Int = 100) {
            self.nearest = max(0, nearest)
            self.candidates = max(0, candidates)
        }
    }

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

    public static var errorDomain: String { "SearchError" }

    public let reason: Reason
    public let subject: String
    public let query: String?
    public let candidates: [String]
    public let limits: Limits

    public init(subject: String, reason: Reason = .missing, query: String? = nil, candidates: [String] = [], limits: Limits = Limits()) {
        self.reason = reason
        self.subject = subject
        self.query = query
        self.candidates = candidates
        self.limits = limits
    }

    public var errorDescription: String? {
        let locale = Locale(identifier: "en")
        let wanted: String? = query.flatMap { text in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        let prefix: String =
            switch reason {
            case .missing: "No"
            case .ambiguous: "Multiple"
            }
        let refused: String = wanted.map { text in "\(prefix) \(subject) matching \(text)" } ?? "\(prefix) \(subject)"
        func listing(_ items: ArraySlice<String>, count: Int) -> String {
            let more = count > items.count ? ["\(count - items.count) more"] : []
            let shown = Array(items) + more
            return shown.formatted(.list(type: .and).locale(locale))
        }
        switch (candidates.first, wanted) {
        case (nil, _): return refused
        case (_?, nil): return "\(refused), candidates: \(listing(candidates.prefix(limits.candidates), count: candidates.count))"
        case (_?, let text?):
            let matcher = SearchMatcher(text, locale: locale)
            let nearest = SearchMatcher.rankedEntries(candidates, limit: limits.nearest) { candidate in matcher.score(title: candidate).map { (candidate, $0) } }
            switch (nearest.entries.first, candidates.count) {
            case (_?, _): return "\(refused), nearest: \(listing(nearest.entries[...], count: nearest.count))"
            case (nil, ...limits.nearest): return "\(refused), candidates: \(listing(candidates[...], count: candidates.count))"
            case (nil, _): return "\(refused), none of \(candidates.count) candidates is near"
            }
        }
    }

    public func encode(to encoder: any Encoder) throws(EncodingError) { try encode(to: encoder, message: localizedDescription) }

    public func encode(to encoder: any Encoder, message: String) throws(EncodingError) {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encodeField("SearchError", forKey: .tag)
        try fields.encodeField(reason, forKey: .reason)
        try fields.encodeField(subject, forKey: .subject)
        try fields.encodeField(query, forKey: .query)
        try fields.encodeField(candidates, forKey: .candidates)
        try fields.encodeField(message, forKey: .message)
    }

    public static func single<Match>(
        _ matches: [Match], subject: String, query: String?, candidates: @autoclosure () -> [String], limits: Limits = Limits(), named: (Match) -> String
    ) -> Result<Match, Self> {
        switch (matches.first, matches.count) {
        case (.some(let match), 1): .success(match)
        case (.none, _): .failure(Self(subject: subject, reason: .missing, query: query, candidates: candidates(), limits: limits))
        case (.some, _): .failure(Self(subject: subject, reason: .ambiguous, query: query, candidates: matches.map(named), limits: limits))
        }
    }
}
