public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ModuleError: CustomNSError, Encodable, LocalizedError {
    associatedtype Reason: ErrorReason, Sendable

    var subject: String { get }
    var reason: Reason { get }
}

private enum ModuleErrorCodingKeys: String, CodingKey {
    case tag = "_tag"
    case subject, reason, values, message, recoverySuggestion
}

private enum WireCaseScope {
    @TaskLocal static var current: (type: ObjectIdentifier, wire: (label: String, words: String, values: [String]))?
}

extension ModuleError {
    // --- [TEXT]

    public var errorDescription: String? {
        let wire = WireCaseScope.current.flatMap { type, wire in type == ObjectIdentifier(Self.self) ? wire : nil } ?? reason.wireCase
        return "\(subject) \(Reason.formatDescription(words: wire.words, values: wire.values))"
    }

    public var errorUserInfo: [String: Any] {
        let causes = reason.underlyingErrors
        return switch causes.count {
            case 0: [:]
            case 1: [NSUnderlyingErrorKey: causes[0]]
            default: [NSMultipleUnderlyingErrorsKey: causes]
        }
    }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws {
        let wire = reason.wireCase
        let overridden: String? = WireCaseScope.$current.withValue((ObjectIdentifier(Self.self), wire)) { errorDescription }
        let message: String = overridden ?? "\(subject) \(Reason.formatDescription(words: wire.words, values: wire.values))"
        var fields = encoder.container(keyedBy: ModuleErrorCodingKeys.self)
        try fields.encode(String(describing: Self.self), forKey: .tag)
        try fields.encode(subject, forKey: .subject)
        try fields.encode(wire.label, forKey: .reason)
        try fields.encode(wire.values, forKey: .values)
        try fields.encode(message, forKey: .message)
        try fields.encodeIfPresent(recoverySuggestion, forKey: .recoverySuggestion)
    }
}
