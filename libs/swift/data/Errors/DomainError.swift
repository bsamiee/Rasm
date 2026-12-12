public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct DomainError<Reason: ErrorReason & Sendable>: ModuleError, Equatable, Sendable, ErrorFactFormattable {
    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    public init(file: URL, reason: Reason) { self.init(subject: file.path(percentEncoded: false), reason: reason) }

    public static var errorTag: String { Reason.errorTag }

    public static var errorDomain: String { Reason.errorTag }

    public func formattedFact() -> String? { errorDescription }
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
