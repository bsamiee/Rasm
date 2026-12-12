public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ModuleError: CustomNSError, Encodable, LocalizedError {
    associatedtype Reason: ErrorReason, Sendable

    static var errorTag: String { get }
    var subject: String { get }
    var reason: Reason { get }
    var customMessage: String? { get }
}

private enum ModuleErrorCodingKeys: String, CodingKey {
    case tag = "_tag"
    case subject, reason, values, message, recoverySuggestion
}

extension ModuleError {
    // --- [TEXT]

    public static var errorTag: String { String(describing: Self.self) }

    public var customMessage: String? { nil }

    public var errorDescription: String? { customMessage ?? reason.errorDescription(for: subject) ?? "\(subject) \(reason.formattedDescription)" }

    public var recoverySuggestion: String? { reason.recoverySuggestion(for: subject) }

    public var errorUserInfo: [String: Any] {
        let causes = reason.underlyingErrors
        return switch causes.count {
        case 0: [:]
        case 1: [NSUnderlyingErrorKey: causes[0]]
        default: [NSMultipleUnderlyingErrorsKey: causes]
        }
    }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws { try ErrorCauseWalker(self).encode(to: encoder) }

    func encodeFields(to encoder: any Encoder) throws {
        let details = reason.wireCase
        var fields = encoder.container(keyedBy: ModuleErrorCodingKeys.self)
        try fields.encode(Self.errorTag, forKey: .tag)
        try fields.encode(subject, forKey: .subject)
        try fields.encode(details.label, forKey: .reason)
        try fields.encode(details.values, forKey: .values)
        try fields.encode(customMessage ?? "\(subject) \(Reason.formatDescription(words: details.words, values: details.values))", forKey: .message)
        try fields.encodeIfPresent(recoverySuggestion, forKey: .recoverySuggestion)
    }
}
