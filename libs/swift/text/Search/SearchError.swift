public import Encoding
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct SearchError: EncodableCause, Equatable, LocalizedError {
    public enum Reason: String, Encodable, Equatable, Sendable {
        private enum CodingKeys: String, CodingKey { case tag = "_tag" }

        case missing = "Missing"
        case ambiguous = "Ambiguous"

        public func encode(to encoder: any Encoder) throws(EncodingError) {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encodeField(rawValue, forKey: .tag)
        }
    }

    private enum CodingKeys: String, CodingKey {
        case tag = "_tag"
        case reason, subject, query, candidates, message
    }

    private static let limits = (nearest: 8, candidates: 100)

    public let reason: Reason
    public let subject: String
    public let query: String?
    public let candidates: [String]

    public init(subject: String, reason: Reason = .missing, query: String? = nil, candidates: [String] = []) {
        self.reason = reason
        self.subject = subject
        self.query = query
        self.candidates = candidates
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
        case (_?, nil): return "\(refused), candidates: \(listing(candidates.prefix(Self.limits.candidates), count: candidates.count))"
        case (_?, let text?):
            let matcher = SearchMatcher(text, locale: locale)
            let nearest = SearchMatcher.rankedEntries(candidates, limit: Self.limits.nearest) { candidate in matcher.score(title: candidate).map { (candidate, $0) } }
            switch (nearest.entries.first, candidates.count) {
            case (_?, _): return "\(refused), nearest: \(listing(nearest.entries[...], count: nearest.count))"
            case (nil, ...Self.limits.nearest): return "\(refused), candidates: \(listing(candidates[...], count: candidates.count))"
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

    public static func single<Match>(_ matches: [Match], subject: String, query: String?, candidates: @autoclosure () -> [String], named: (Match) -> String) -> Result<Match, Self> {
        switch (matches.first, matches.count) {
        case (.some(let match), 1): .success(match)
        case (.none, _): .failure(Self(subject: subject, reason: .missing, query: query, candidates: candidates()))
        case (.some, _): .failure(Self(subject: subject, reason: .ambiguous, query: query, candidates: matches.map(named)))
        }
    }
}
