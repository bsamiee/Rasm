public import CasePaths
public import Errors

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum ColorReason {
    case unsolvedContrast(residual: Double)

    public func recoverySuggestion(for _: String) -> String? { "Adjust the seed colors or viewing conditions to satisfy contrast and distinction requirements." }
}
