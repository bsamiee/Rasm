package import CasePaths
package import Errors
package import Files
package import Foundation
package import Processes
internal import Subprocess
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason package enum DiagnosticReason {
    case timedOut(Duration)
    case cancelled
    case malformed(NSError)
    case process(DomainError<ProcessReason>)
    case file(DomainError<FileReason>)
    case system(Errno)
    case foundation(NSError)
}

extension DiagnosticReason {
    package static func lifting(_ error: any Error, subject: String) -> DomainError<Self>? {
        switch error {
        case let error as SubprocessError: DomainError(subject: subject, reason: .process(DomainError(subject: subject, reason: .subprocess(error))))
        case let error as DecodingError: DomainError(subject: subject, reason: .malformed(.preservingCodingContext(error)))
        default: nil
        }
    }
}
