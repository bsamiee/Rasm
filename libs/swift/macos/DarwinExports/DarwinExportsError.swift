import CasePaths
import Errors
import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

struct DarwinExportsError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    enum Reason {
        case malformed(NSError)
        case unsupported(supported: [String])
        case vision(NSError)
        case encoding
    }

    let subject: String
    let reason: Reason
}
