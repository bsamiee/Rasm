public import CasePaths
public import Encoding

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason public enum ColorReason {
    case unsolvedContrast(residual: Double)
    case outOfGamut(gamut: ColorGamut, excursion: Double)

    public func recoverySuggestion(for _: String) -> String? {
        switch self {
        case .unsolvedContrast: "Adjust the seed colors or viewing conditions to satisfy contrast and distinction requirements."
        case .outOfGamut: "Adjust the seed colors or select a gamut that contains the generated colors."
        }
    }
}
