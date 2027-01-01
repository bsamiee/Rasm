public import CasePaths
public import Encoding

// --- [TYPES] ---------------------------------------------------------------------------

@CasePathable @DomainError public enum ColorError: Equatable {
    case unverified([SolvedColorScheme.Finding])
    case invalidHex(String)

    public var errorDescription: String? {
        switch self {
        case .unverified(let findings):
            findings.first.map { first in
                let more = findings.count > 1 ? " and \(findings.count - 1) more" : ""
                return "unverified \(first)\(more)"
            } ?? "unverified"
        case .invalidHex: reason.description
        }
    }

    public var recoverySuggestion: String? {
        switch self {
        case .unverified(let findings):
            switch findings.first?.shortfall {
            case .contrast, .distinction, nil: "Adjust the seed colors or viewing conditions to satisfy contrast and distinction requirements."
            case .gamut: "Adjust the seed colors or select a gamut that contains the generated colors."
            }
        case .invalidHex: "Write a color as 3, 4, 6 or 8 hexadecimal digits."
        }
    }
}
