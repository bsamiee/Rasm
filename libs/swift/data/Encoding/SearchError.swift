package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct SearchError: Encodable, Equatable, LocalizedError {
    package enum Reason: String, Encodable, Equatable, Sendable {
        case missing = "Missing"
        case ambiguous = "Ambiguous"

        package func encode(to encoder: any Encoder) throws { try encoder.encodeTag(rawValue) }
    }

    private enum CodingKeys: CodingKey {
        case reason, subject, query, candidates, message
    }

    private static let limits = (nearest: 8, candidates: 100)

    package let reason: Reason
    package let subject: String
    package let query: String?
    package let candidates: [String]

    package init(subject: String, reason: Reason = .missing, query: String? = nil, candidates: [String] = []) {
        self.reason = reason
        self.subject = subject
        self.query = query
        self.candidates = candidates
    }

    package var errorDescription: String? {
        let prefix: String =
            switch reason {
                case .missing: "No"
                case .ambiguous: "Multiple"
            }
        let refused: String = query.map { query in "\(prefix) \(subject) matching \(query)" } ?? "\(prefix) \(subject)"
        let nearest: [String] = query.map { query in candidates.filter { candidate in candidate.localizedStandardContains(query) } } ?? []
        let listing: ([String], Int) -> String = { (items: [String], limit: Int) -> String in
            let more: [String] = items.count > limit ? ["\(items.count - limit) more"] : []
            let shown: [String] = Array(items.prefix(limit)) + more
            return shown.formatted(.list(type: .and).locale(Locale(identifier: "en")))
        }
        let listed: String =
            switch (query, nearest.isEmpty, candidates.count > Self.limits.nearest) {
                case (.none, _, _): "candidates: \(listing(candidates, Self.limits.candidates))"
                case (.some, false, _): "nearest: \(listing(nearest, Self.limits.nearest))"
                case (.some, true, true): "none of \(candidates.count) candidates is near"
                case (.some, true, false): "candidates: \(listing(candidates, Self.limits.nearest))"
            }
        return candidates.isEmpty ? refused : "\(refused), \(listed)"
    }

    package func encode(to encoder: any Encoder) throws { try encode(to: encoder, message: localizedDescription) }

    package func encode(to encoder: any Encoder, message: String) throws {
        var fields = try encoder.encodeTag(String(describing: Self.self), keyedBy: CodingKeys.self)
        try fields.encode(reason, forKey: .reason)
        try fields.encode(subject, forKey: .subject)
        try fields.encodeIfPresent(query, forKey: .query)
        try fields.encode(candidates, forKey: .candidates)
        try fields.encode(message, forKey: .message)
    }

    package static func single<Match>(_ matches: [Match], subject: String, query: String?, candidates: @autoclosure () -> [String], named: (Match) -> String) -> Result<Match, Self> {
        switch (matches.first, matches.count) {
            case (.some(let match), 1): .success(match)
            case (.none, _): .failure(Self(subject: subject, reason: .missing, query: query, candidates: candidates()))
            case (.some, _): .failure(Self(subject: subject, reason: .ambiguous, query: query, candidates: matches.map(named)))
        }
    }
}
