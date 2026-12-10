package import CasePaths
package import Errors
package import Foundation
package import Subprocess
package import System

// --- [TYPES] ---------------------------------------------------------------------------

package typealias ProcessError = DomainError<ProcessReason>

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
package enum ProcessReason {
    case subprocess(SubprocessError)
    case exit(TerminationStatus, standardError: String)
    case timedOut(Duration)
    case cancelled
    case notFound
    case system(Errno)
    case mach(MachStatus)
    case foundation(NSError)
}

extension ProcessError {
    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case is CancellationError: Self(subject: subject, reason: .cancelled)
                case let error as Self: error
                case let error as SubprocessError: Self(subject: subject, reason: .subprocess(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }
}
