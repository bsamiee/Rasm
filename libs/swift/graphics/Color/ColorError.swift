public import CasePaths
public import Errors

// --- [ERRORS] --------------------------------------------------------------------------

public struct ColorError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    public enum Reason {
        case unsolvedContrast(residual: Double)
    }

    public let subject: String
    public let reason: Reason

    public init(subject: String, reason: Reason) {
        self.subject = subject
        self.reason = reason
    }

    public var recoverySuggestion: String? {
        "Adjust the seed colors or viewing conditions to satisfy contrast and distinction requirements."
    }
}
