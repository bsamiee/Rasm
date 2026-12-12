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

    public func encode(to encoder: any Encoder) throws { try EncodedError(error: self, causes: .nest).encode(to: encoder) }

    func encodeFields(to encoder: any Encoder) throws {
        let details = reason.wireCase
        var fields = encoder.container(keyedBy: ModuleErrorCodingKeys.self)
        try fields.encode(Self.errorTag, forKey: .tag)
        try fields.encode(subject, forKey: .subject)
        try fields.encode(details.label, forKey: .reason)
        try fields.encode(details.values, forKey: .values)
        let message = customMessage ?? reason.errorDescription(for: subject) ?? "\(subject) \(Reason.formatDescription(words: details.words, values: details.values))"
        try fields.encode(message, forKey: .message)
        try fields.encodeIfPresent(recoverySuggestion, forKey: .recoverySuggestion)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

public struct DomainError<Reason: ErrorReason & Sendable>: ModuleError, Equatable, Sendable {
    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    public init(file: URL, reason: Reason) { self.init(subject: file.path(percentEncoded: false), reason: reason) }

    public static var errorTag: String { Reason.errorTag }

    public static var errorDomain: String { Reason.errorTag }

}

extension DomainError {
    public static func catching<Value: ~Copyable, Failure: Error>(subject: @autoclosure () -> String? = nil, as reason: (Failure) -> Reason, _ body: () throws(Failure) -> Value) throws(Self) -> Value
    { do throws(Failure) { return try body() } catch { throw .init(subject: subject() ?? Self.subject(of: error), reason: reason(error)) } }

    public static func catching<Value: ~Copyable, Failure: Error>(
        subject: @autoclosure () -> String? = nil, as reason: (Failure) -> Reason, _ body: () async throws(Failure) -> Value
    ) async throws(Self) -> Value { do throws(Failure) { return try await body() } catch { throw .init(subject: subject() ?? Self.subject(of: error), reason: reason(error)) } }

    private static func subject(of error: any Error) -> String { (error as? any ModuleError)?.subject ?? (error as NSError).domain }
}

extension DomainError where Reason: ClassifyingReason {
    public init(subject: String?, _ error: any Error) {
        let subject = subject ?? Self.subject(of: error)
        self = error as? Self ?? Reason.lifting(error, subject: subject) ?? Self(subject: subject, reason: Reason(classifying: error))
    }

    public init(file: URL, _ error: any Error) { self.init(subject: file.path(percentEncoded: false), error) }

    public static func catching<Value: ~Copyable>(subject: @autoclosure () -> String? = nil, _ body: () throws -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw .init(subject: subject(), error) }
    }

    public static func catching<Value: ~Copyable>(subject: @autoclosure () -> String? = nil, _ body: () async throws -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw .init(subject: subject(), error) }
    }
}
