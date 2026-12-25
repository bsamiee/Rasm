public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: DomainError, names: named(aggregateCase), named(errorDomain), named(reason), named(errorDescription), named(recoverySuggestion), named(errorUserInfo))
public macro DomainError() = #externalMacro(module: "EncodingMacros", type: "DomainErrorMacro")

public protocol DomainError: CustomNSError, Encodable, Equatable, LocalizedError, Sendable {
    var reason: ErrorReason { get }
    var underlyingErrors: [any Error] { get }
}

extension DomainError {
    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.reason == rhs.reason }

    public var underlyingErrors: [any Error] { reason.underlyingErrors }

    public var foundationUserInfo: [String: Any] {
        switch underlyingErrors {
        case let errors where errors.count > 1: [NSMultipleUnderlyingErrorsKey: errors]
        case let errors: errors.first.map { [NSUnderlyingErrorKey: $0] } ?? [:]
        }
    }

    public var underlyingRecoverySuggestion: String? { underlyingErrors.lazy.compactMap { ($0 as NSError).localizedRecoverySuggestion }.first }

    public func encode(to encoder: any Encoder) throws(any Error) { try EncodedError(self, causes: .nested).encode(to: encoder) }

    public static func catching<Value: ~Copyable, Failure: Error>(_ call: @autoclosure () throws(Failure) -> Value, as failure: (Failure) -> Self) throws(Self) -> Value {
        do throws(Failure) { return try call() } catch { throw failure(error) }
    }

    public static func catching<Value: ~Copyable, Failure: Error>(_ call: @autoclosure () async throws(Failure) -> Value, as failure: (Failure) -> Self) async throws(Self) -> Value {
        do throws(Failure) { return try await call() } catch { throw failure(error) }
    }
}

public protocol ClassifyingError: DomainError { init(classifying error: any Error) }

extension ClassifyingError {
    public init(_ error: any Error) { self = error as? Self ?? Self(classifying: error) }

    public static func catching<Value: ~Copyable>(_ body: () throws(any Error) -> Value) throws(Self) -> Value { do { return try body() } catch { throw Self(error) } }

    public static func catching<Value: ~Copyable>(_ body: () async throws(any Error) -> Value) async throws(Self) -> Value { do { return try await body() } catch { throw Self(error) } }

    public static func checkCancellation() throws(Self) { try catching { try Task.checkCancellation() } }
}
