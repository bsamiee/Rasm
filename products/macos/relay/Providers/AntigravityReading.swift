internal import Encoding
internal import Foundation

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct AntigravityReading: Sendable {
    // --- [STATUS_LINE]

    private struct StatusLine: Decodable {
        struct Bucket: Decodable, Sendable {
            private enum CodingKeys: CodingKey { case remainingFraction, disabled, resetTime, resetInSeconds }

            let remainingFraction: Double?
            let disabled: Bool?
            let resetTime: Date?
            let resetInSeconds: TimeInterval?

            init(from decoder: any Decoder) throws(DecodingError) {
                (remainingFraction, disabled, resetTime, resetInSeconds) = try DecodingError.converting(at: decoder.codingPath) {
                    let fields = try decoder.container(keyedBy: CodingKeys.self)
                    let resetTime: Date? =
                        switch Result(catching: { try fields.decodeIfPresent(Date.self, forKey: .resetTime) }) {
                        case .success(let value): value
                        case .failure: nil
                        }
                    let resetInSeconds: TimeInterval? =
                        switch Result(catching: { try fields.decodeIfPresent(TimeInterval.self, forKey: .resetInSeconds) }) {
                        case .success(let value): value
                        case .failure: nil
                        }
                    return try (
                        fields.decodeIfPresent(Double.self, forKey: .remainingFraction).flatMap { (0...1).contains($0) ? $0 : nil }, fields.decodeIfPresent(Bool.self, forKey: .disabled), resetTime,
                        resetInSeconds
                    )
                }
            }

            func resetsAt(observedAt: Date) -> Date? {
                switch (resetTime, resetInSeconds) {
                case (let time?, _): time.timeIntervalSince1970 == 0 ? nil : time
                case (nil, let seconds?) where seconds >= 0: observedAt.addingTimeInterval(seconds)
                case (nil, _): nil
                }
            }
        }

        let email: String?
        let planTier: AccountUsage.Reported<String>?
        let quota: AccountUsage.Reported<[String: AccountUsage.Reported<Bucket>]>?
    }

    private enum KnownBucket: String, CaseIterable {
        case geminiWeekly = "gemini-weekly"
        case geminiFiveHour = "gemini-5h"
        case thirdPartyWeekly = "3p-weekly"
        case thirdPartyFiveHour = "3p-5h"

        var label: String {
            switch self {
            case .geminiWeekly: "Gemini weekly"
            case .geminiFiveHour: "Gemini 5h"
            case .thirdPartyWeekly: "Claude and GPT weekly"
            case .thirdPartyFiveHour: "Claude and GPT 5h"
            }
        }

        static let positions = Dictionary(uniqueKeysWithValues: allCases.enumerated().map { offset, bucket in (bucket.rawValue, offset) })
    }

    private static let decoder = JSONDecoder(dateDecodingStrategy: .iso8601, keyDecodingStrategy: .convertFromSnakeCase)

    // --- [READING]

    let identity: AccountIdentity
    let usage: AccountUsage

    static func decode(_ data: Data, observedAt: Date) throws(AccountError) -> Self? {
        let status = try AccountError.catching { try decoder.decode(StatusLine.self, from: data) }
        let email = status.email.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.flatMap { $0.isEmpty ? nil : $0 }
        return try email.flatMap { email throws(AccountError) in
            let ordered = status.quota?.value?.sorted { lhs, rhs in (KnownBucket.positions[lhs.key] ?? .max, lhs.key) < (KnownBucket.positions[rhs.key] ?? .max, rhs.key) } ?? []
            let windows = ordered.compactMap { id, report in
                report.value.flatMap { bucket -> RateLimitWindow? in
                    switch (bucket.disabled, bucket.remainingFraction) {
                    case (true?, _), (_, nil): nil
                    case (_, let fraction?):
                        switch Result(catching: { () throws(AccountError) in
                            try RateLimitWindow(kind: .model(KnownBucket(rawValue: id)?.label ?? id), percent: 100 - fraction * 100, resetsAt: bucket.resetsAt(observedAt: observedAt))
                        }) {
                        case .success(let window): window
                        case .failure: nil
                        }
                    }
                }
            }
            switch windows.count {
            case 0: return nil
            default:
                let identity = try AccountIdentity(accountID: email.lowercased(), organizationID: nil, email: email, plan: status.planTier?.value)
                let usage = AccountUsage(windows: windows, ordinaryUsageAllowed: nil, observedAt: observedAt, signInExpiresAt: nil)
                return Self(identity: identity, usage: usage)
            }
        }
    }
}
