public import Foundation
internal import Search

// --- [ERRORS] --------------------------------------------------------------------------

public struct SearchError: HoistableError, Equatable, LocalizedError {
    public enum Reason: String, Encodable, Equatable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case tag = "_tag"
        }

        case missing = "Missing"
        case ambiguous = "Ambiguous"

        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(rawValue, forKey: .tag)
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
        let nearest: [String] =
            wanted.map { text in
                SearchMatcher(text, locale: Locale(identifier: "en")).ranked(candidates) { candidate in
                    (title: candidate, keywords: [], subtitle: nil)
                }
            } ?? []
        func listing(_ items: [String], limit: Int) -> String {
            let more: [String] = items.count > limit ? ["\(items.count - limit) more"] : []
            let shown: [String] = Array(items.prefix(limit)) + more
            return shown.formatted(.list(type: .and).locale(Locale(identifier: "en")))
        }
        let listed: String =
            switch (wanted, nearest.isEmpty, candidates.count > Self.limits.nearest) {
                case (.none, _, _): "candidates: \(listing(candidates, limit: Self.limits.candidates))"
                case (.some, false, _): "nearest: \(listing(nearest, limit: Self.limits.nearest))"
                case (.some, true, true): "none of \(candidates.count) candidates is near"
                case (.some, true, false): "candidates: \(listing(candidates, limit: Self.limits.nearest))"
            }
        return candidates.isEmpty ? refused : "\(refused), \(listed)"
    }

    public func encode(to encoder: any Encoder) throws { try encode(to: encoder, message: localizedDescription) }

    public func encode(to encoder: any Encoder, message: String) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(String(describing: Self.self), forKey: .tag)
        try fields.encode(reason, forKey: .reason)
        try fields.encode(subject, forKey: .subject)
        try fields.encodeIfPresent(query, forKey: .query)
        try fields.encode(candidates, forKey: .candidates)
        try fields.encode(message, forKey: .message)
    }

    public static func single<Match>(_ matches: [Match], subject: String, query: String?, candidates: @autoclosure () -> [String], named: (Match) -> String) -> Result<Match, Self> {
        switch (matches.first, matches.count) {
            case (.some(let match), 1): .success(match)
            case (.none, _): .failure(Self(subject: subject, reason: .missing, query: query, candidates: candidates()))
            case (.some, _): .failure(Self(subject: subject, reason: .ambiguous, query: query, candidates: matches.map(named)))
        }
    }
}
