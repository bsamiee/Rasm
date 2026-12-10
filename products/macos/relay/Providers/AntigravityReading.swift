import Encoding
import Errors
import Foundation

// --- [MODELS] --------------------------------------------------------------------------

nonisolated struct AntigravityReading: Sendable {
    // --- [STATUS_LINE]

    private struct StatusLine: Decodable {
        struct Bucket: Decodable {
            let remainingFraction: Double?
            let disabled: Bool?
            let resetTime: Date?
            let resetInSeconds: TimeInterval?

            func resetsAt(observedAt: Date) -> Date? {
                switch (resetTime, resetInSeconds) {
                    case (let time?, _): time.timeIntervalSince1970 == 0 ? nil : time
                    case (nil, let seconds?) where seconds >= 0: observedAt.addingTimeInterval(seconds)
                    case (nil, _): nil
                }
            }
        }

        let email: String?
        let planTier: String?
        let quota: [String: Bucket]?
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

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    // --- [READING]

    let identity: AccountIdentity
    let usage: AccountUsage

    static func decode(_ data: Data, observedAt: Date) throws(AccountError) -> Self? {
        let status = try decoder.decode(StatusLine.self, from: data, subject: "Antigravity status line")
        guard let email = status.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty, let quota = status.quota else { return nil }
        let samples = quota.compactMap { id, bucket -> (id: String, remaining: Double, resetsAt: Date?)? in
            guard bucket.disabled != true, let remaining = bucket.remainingFraction else { return nil }
            return (id, remaining, bucket.resetsAt(observedAt: observedAt))
        }
        guard !samples.isEmpty else { return nil }
        let ordered = samples.sorted { lhs, rhs in (KnownBucket.positions[lhs.id] ?? .max, lhs.id) < (KnownBucket.positions[rhs.id] ?? .max, rhs.id) }
        let windows = try AggregateError.traverse(ordered) { sample in
            AggregateError.lift(
                Result { () throws(AccountError) in
                    let label = KnownBucket(rawValue: sample.id)?.label ?? sample.id
                    guard (0...1).contains(sample.remaining) else { throw AccountError(subject: "\(label) remaining fraction \(sample.remaining)", reason: .outOfRange) }
                    return try RateLimitWindow(kind: .model(label), percent: 100 - sample.remaining * 100, resetsAt: sample.resetsAt)
                },
                \.self,
            )
        }
        .mapError { causes in AccountError(subject: "Antigravity usage", reason: .invalid(causes)) }
        .get()
        let identity = try AccountIdentity(accountID: email.lowercased(), organizationID: nil, email: email, plan: status.planTier)
        let usage = AccountUsage(windows: windows, ordinaryUsageAllowed: nil, observedAt: observedAt, signInExpiresAt: nil)
        return Self(identity: identity, usage: usage)
    }
}
