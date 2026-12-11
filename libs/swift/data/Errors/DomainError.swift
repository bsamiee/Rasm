internal import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

public struct DomainError<Reason: ErrorReason & Sendable>: ModuleError, Equatable, Sendable, ErrorFactFormattable {
    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    public static var errorTag: String { Reason.errorTag }

    public static var errorDomain: String { Reason.errorTag }

    public func formattedFact() -> String? { errorDescription }
}
