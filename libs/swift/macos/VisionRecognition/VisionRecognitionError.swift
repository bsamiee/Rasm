public import CasePaths
public import Encoding
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct VisionRecognitionError: DomainError {
    @CasePathable @ErrorReason public enum Reason {
        case unsupportedLanguages(requested: [Locale.Language], supported: [Locale.Language])
        case cancelled
        case vision(NSError)
    }
}
