public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: DomainError, names: named(errors), named(errorDomain), named(reason), named(errorDescription), named(recoverySuggestion), named(errorUserInfo))
public macro DomainError() = #externalMacro(module: "EncodingMacros", type: "DomainErrorMacro")

public protocol DomainError: CustomNSError, Encodable, LocalizedError, Sendable {
    var reason: ErrorReason { get }
    var underlyingErrors: [any Error] { get }
}

extension DomainError {
    public var underlyingErrors: [any Error] { reason.underlyingErrors }

    public var foundationUserInfo: [String: Any] {
        switch underlyingErrors {
        case let errors where errors.count > 1: [NSMultipleUnderlyingErrorsKey: errors]
        case let errors: errors.first.map { [NSUnderlyingErrorKey: $0] } ?? [:]
        }
    }

    public var underlyingRecoverySuggestion: String? {
        let suggestions = underlyingErrors.lazy.map { error -> String? in (error as NSError).localizedRecoverySuggestion }
        return suggestions.first { suggestion in suggestion != nil } ?? nil
    }

    public func encode(to encoder: any Encoder) throws(any Error) { try EncodedError(self, causes: .nested).encodeFields(to: encoder) }

    public static func catching<Value: ~Copyable, Failure: Error>(_ call: @autoclosure () throws(Failure) -> Value, as failure: (Failure) -> Self) throws(Self) -> Value {
        do throws(Failure) { return try call() } catch { throw failure(error) }
    }
}

public protocol ClassifyingError: DomainError { init(classifying error: any Error) }

extension ClassifyingError {
    public init(_ error: any Error) { self = error as? Self ?? Self(classifying: error) }

    public static func catching<Value: ~Copyable>(_ body: () throws(any Error) -> Value) throws(Self) -> Value { do { return try body() } catch { throw Self(error) } }

    public static func catching<Value: ~Copyable>(_ body: () async throws(any Error) -> Value) async throws(Self) -> Value { do { return try await body() } catch { throw Self(error) } }
}
