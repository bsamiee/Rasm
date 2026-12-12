package import CasePaths
package import Errors
package import Foundation
package import Subprocess
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason package enum ProcessReason {
    case subprocess(SubprocessError)
    case exit(TerminationStatus, standardError: String)
    case timedOut(Duration)
    case cancelled
    case notFound
    case system(Errno)
    case mach(MachStatus)
    case foundation(NSError)
}

extension DomainError where Reason == ProcessReason { package var cause: any Error { reason.is(\.cancelled) ? CancellationError() : reason.underlyingErrors.first ?? self } }
