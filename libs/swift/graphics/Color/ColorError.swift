public import CasePaths
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum ColorError {
    case unverified(VerificationFinding)

    public var recoverySuggestion: String? {
        switch self {
        case .unverified(.contrast), .unverified(.distinction): "Adjust the seed colors or viewing conditions to satisfy contrast and distinction requirements."
        case .unverified(.gamut): "Adjust the seed colors or select a gamut that contains the generated colors."
        }
    }
}
