import CasePaths
import Encoding
import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage struct DarwinExportsError: DomainError {
    @CasePathable @ErrorReason enum Reason {
        case malformed(DecodingError)
        case unsupported(requested: [Locale.Language], supported: [Locale.Language])
        case cancelled
        case vision(NSError)
        case encoding(EncodingError)
    }
}
