package import CasePaths
package import Errors
package import Files
package import Foundation
package import Processes
import Subprocess
package import System
package import Trust

// --- [ERRORS] --------------------------------------------------------------------------

package struct DiagnosticError: ModuleError, Equatable {
    @CasePathable
    @ErrorReason
    package enum Reason {
        case timedOut(Duration)
        case cancelled
        case malformed(NSError)
        case trust(TrustError)
        case process(ProcessError)
        case file(FileError)
        case system(Errno)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case is CancellationError: Self(subject: subject, reason: .cancelled)
                case let error as Self: error
                case let error as SubprocessError: Self(subject: subject, reason: .process(ProcessError(subject: subject, reason: .subprocess(error))))
                case let error as DecodingError: Self(subject: subject, reason: .malformed(.preservingCodingContext(error)))
                case let error as TrustError: Self(subject: subject, reason: .trust(error))
                case let error as ProcessError: Self(subject: subject, reason: .process(error))
                case let error as FileError: Self(subject: subject, reason: .file(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }
}
