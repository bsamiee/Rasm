internal import Algorithms
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

@attached(extension, conformances: DomainError, names: named(errorDomain), named(reason), named(errors)) public macro DomainError() = #externalMacro(module: "EncodingMacros", type: "DomainErrorMacro")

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

    public var underlyingRecoverySuggestion: String? { underlyingErrors.firstNonNil { ($0 as NSError).localizedRecoverySuggestion } }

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

// --- [OPERATIONS] ----------------------------------------------------------------------

extension Error {
    package func raise() throws(Self) { throw self }

    public static func require(_ condition: Bool, _ failure: @autoclosure () -> Self) throws(Self) { try (condition ? nil : failure())?.raise() }

    @_lifetime(copy value) public static func require<Value: ~Copyable & ~Escapable>(_ value: consuming Value?, or failure: @autoclosure () -> Self) throws(Self) -> Value {
        switch consume value {
        case let value?: value
        case nil: throw failure()
        }
    }

    package static func failure(of body: () throws(Self) -> Void) -> Self? { Result(catching: body).failure }
    package static func failure(of body: () async throws(Self) -> Void) async -> Self? { await Result(catching: body).failure }
}

extension Sequence {
    package func forEach<Failure: Error>(_ body: (Element) throws(Failure) -> Void) throws(Failure) { for element in self { try body(element) } }

    package func folded<Value, Failure: Error>(from start: Value, _ step: (Value, Element) throws(Failure) -> Value) throws(Failure) -> Value {
        var value = start
        try forEach { element throws(Failure) in value = try step(value, element) }
        return value
    }
}
