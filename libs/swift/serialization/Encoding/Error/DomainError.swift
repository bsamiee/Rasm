public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ModuleError: CustomNSError, Encodable, LocalizedError {
    associatedtype Reason: ErrorReason, Sendable

    static var errorTag: String { get }
    var subject: String { get }
    var reason: Reason { get }
    var underlyingErrors: [any Error] { get }
    var customMessage: String? { get }
    var encodedValues: [String]? { get }
}

public protocol DomainError: ModuleError, Equatable { init(subject: String, reason: Reason) }

public protocol ClassifyingError: DomainError { init(subject: String, classifying error: any Error) }

private enum ModuleErrorCodingKeys: String, CodingKey {
    case tag = "_tag"
    case subject, reason, values, message, recoverySuggestion
}

extension NSError {
    public static func userInfo(underlying errors: [any Error]) -> [String: Any] {
        switch errors.first {
        case nil: [:]
        case let error? where errors.count == 1: [NSUnderlyingErrorKey: error]
        default: [NSMultipleUnderlyingErrorsKey: errors]
        }
    }
}

extension ModuleError {
    // --- [TEXT]

    public static var errorTag: String { String(describing: Self.self) }

    public var customMessage: String? { nil }

    public var encodedValues: [String]? { nil }

    public var errorDescription: String? { customMessage ?? reason.errorDescription(for: subject) ?? "\(subject) \(reason.formattedDescription)" }

    public var recoverySuggestion: String? { reason.recoverySuggestion(for: subject) }

    public var underlyingErrors: [any Error] { reason.underlyingErrors }

    public var errorUserInfo: [String: Any] { NSError.userInfo(underlying: underlyingErrors) }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws { try EncodedError(error: self, causes: .nest).encode(to: encoder) }

    func encodeFields(to encoder: any Encoder) throws {
        let details = reason.wireCase
        let values = encodedValues ?? details.values
        var fields = encoder.container(keyedBy: ModuleErrorCodingKeys.self)
        try fields.encode(Self.errorTag, forKey: .tag)
        try fields.encode(subject, forKey: .subject)
        try fields.encode(details.label, forKey: .reason)
        try fields.encode(values, forKey: .values)
        let message = customMessage ?? reason.errorDescription(for: subject) ?? "\(subject) \(Reason.formatDescription(words: details.words, values: values))"
        try fields.encode(message, forKey: .message)
        try fields.encodeIfPresent(recoverySuggestion, forKey: .recoverySuggestion)
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

@attached(member, names: named(subject), named(reason), named(init), named(errorDomain), named(errorDescription), named(recoverySuggestion), named(errorUserInfo)) public macro ErrorStorage() =
    #externalMacro(module: "CodingMacros", type: "ErrorStorageMacro")

extension DomainError {
    public init(file: URL, reason: Reason) { self.init(subject: file.path(percentEncoded: false), reason: reason) }

    public static var errorTag: String { Reason.errorTag }

    public static var errorDomain: String { errorTag }

    public static func catching<Value: ~Copyable, Failure: Error>(subject: @autoclosure () -> String? = nil, as reason: (Failure) -> Reason, _ body: () throws(Failure) -> Value) throws(Self) -> Value
    { do throws(Failure) { return try body() } catch { throw .init(subject: subject() ?? Self.subject(of: error), reason: reason(error)) } }

    public static func catching<Value: ~Copyable, Failure: Error>(
        subject: @autoclosure () -> String? = nil, as reason: (Failure) -> Reason, _ body: () async throws(Failure) -> Value
    ) async throws(Self) -> Value { do throws(Failure) { return try await body() } catch { throw .init(subject: subject() ?? Self.subject(of: error), reason: reason(error)) } }

    fileprivate static func subject(of error: any Error) -> String { (error as? any ModuleError)?.subject ?? (error as NSError).domain }
}

extension ClassifyingError {
    public init(subject: String?, _ error: any Error) {
        let subject = subject ?? Self.subject(of: error)
        self = error as? Self ?? Self(subject: subject, classifying: error)
    }

    public init(file: URL, _ error: any Error) { self.init(subject: file.path(percentEncoded: false), error) }

    public static func catching<Value: ~Copyable>(subject: @autoclosure () -> String? = nil, _ body: () throws -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw .init(subject: subject(), error) }
    }

    public static func catching<Value: ~Copyable>(subject: @autoclosure () -> String? = nil, _ body: () async throws -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw .init(subject: subject(), error) }
    }
}
