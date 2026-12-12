import CasePaths
import Errors
import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason enum DarwinExportsReason {
    case malformed(NSError)
    case unsupported(supported: [String])
    case vision(NSError)
    case encoding(NSError)
}
