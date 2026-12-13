public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public protocol ModuleError: CustomNSError, Encodable, LocalizedError, Sendable {
    associatedtype Reason: ErrorReason

    static var errorTag: String { get }
    var reason: Reason { get }
}

public protocol DomainError: ModuleError { init(_ reason: Reason) }

public protocol ClassifyingError: DomainError {
    static func reason(classifying error: any Error) -> Reason
    init(_ error: any Error)
}

private enum ModuleErrorCodingKeys: String, CodingKey {
    case tag = "_tag"
    case reason
    case values
    case message
    case recoverySuggestion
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

    public static var errorTag: String { Reason.errorTag }

    public static var errorDomain: String { errorTag }

    public var errorDescription: String? { reason.formattedDescription }

    public var recoverySuggestion: String? { reason.recoverySuggestion }

    public var underlyingErrors: [any Error] { reason.underlyingErrors }

    public var errorUserInfo: [String: Any] { NSError.userInfo(underlying: underlyingErrors) }

    // --- [ENCODING]

    public func encode(to encoder: any Encoder) throws(EncodingError) { try EncodedError(error: self, causes: .nest).encode(to: encoder) }

    func encodeFields(to encoder: any Encoder) throws(EncodingError) {
        let wire = reason.wireCase
        try EncodingError.converting(self, at: encoder.codingPath) {
            var fields = encoder.container(keyedBy: ModuleErrorCodingKeys.self)
            try fields.encode(Self.errorTag, forKey: .tag)
            try fields.encode(wire.label, forKey: .reason)
            try fields.encode(wire.values, forKey: .values)
            try fields.encode(Reason.formatted(wire), forKey: .message)
            try fields.encodeIfPresent(recoverySuggestion, forKey: .recoverySuggestion)
        }
    }
}

// --- [ERRORS] --------------------------------------------------------------------------

@attached(member, names: named(reason), named(init), named(errorDomain), named(errorDescription), named(recoverySuggestion), named(errorUserInfo))
@attached(memberAttribute)
@attached(extension, conformances: DomainError, ClassifyingError)
public macro DomainError(tag: String? = nil) = #externalMacro(module: "EncodingMacros", type: "DomainErrorMacro")

@attached(member, names: named(reason), named(init), named(errorDomain), named(errorDescription), named(recoverySuggestion), named(errorUserInfo))
public macro ErrorStorage() = #externalMacro(module: "EncodingMacros", type: "ErrorStorageMacro")

extension DomainError {
    public static func catching<Value: ~Copyable, Failure: Error>(as reason: (Failure) -> Reason, _ body: () throws(Failure) -> Value) throws(Self) -> Value {
        do throws(Failure) { return try body() } catch { throw .init(reason(error)) }
    }

    public static func catching<Value: ~Copyable, Failure: Error>(as reason: (Failure) -> Reason, _ body: () async throws(Failure) -> Value) async throws(Self) -> Value {
        do throws(Failure) { return try await body() } catch { throw .init(reason(error)) }
    }
}

extension ClassifyingError {
    public init(_ error: any Error) { self = error as? Self ?? Self(Self.reason(classifying: error)) }

    public static func catching<Value: ~Copyable>(_ body: () throws(any Error) -> Value) throws(Self) -> Value {
        do { return try body() } catch { throw Self(error) }
    }

    public static func catching<Value: ~Copyable>(_ body: () async throws(any Error) -> Value) async throws(Self) -> Value {
        do { return try await body() } catch { throw Self(error) }
    }
}
