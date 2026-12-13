import CasePaths
import Encoding
import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage struct DarwinExportsError: DomainError {
    @CasePathable @ErrorReason enum Reason {
        case malformed(NSError)
        case unsupported(supported: [String])
        case vision(NSError)
        case encoding(NSError)
    }
}
