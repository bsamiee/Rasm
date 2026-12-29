public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: DomainError, names: named(errors), named(errorDomain), named(reason)) public macro DomainError() = #externalMacro(module: "EncodingMacros", type: "DomainErrorMacro")

public protocol DomainError: CustomNSError, Encodable, LocalizedError, Sendable {
    var reason: ErrorReason { get }
    var underlyingErrors: [any Error] { get }
}

extension DomainError {
    public var errorDescription: String? { reason.description }
    public var recoverySuggestion: String? { underlyingRecoverySuggestion }
    public var underlyingErrors: [any Error] { reason.underlyingErrors }
    public var errorUserInfo: [String: Any] {
        switch underlyingErrors {
        case let errors where errors.count > 1: [NSMultipleUnderlyingErrorsKey: errors]
        case let errors: errors.first.map { [NSUnderlyingErrorKey: $0] } ?? [:]
        }
    }

    public var underlyingRecoverySuggestion: String? { underlyingErrors.lazy.compactMap { error in (error as NSError).localizedRecoverySuggestion }.first { _ in true } }

    public func encode(to encoder: any Encoder) throws(any Error) { try EncodedError(self, causes: .nested).encode(to: encoder) }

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
