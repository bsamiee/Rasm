package import CasePaths
package import Errors
package import Files
package import Foundation
package import Processes
internal import Subprocess
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
package enum DiagnosticReason {
    case timedOut(Duration)
    case cancelled
    case malformed(NSError)
    case process(DomainError<ProcessReason>)
    case file(DomainError<FileReason>)
    case system(Errno)
    case foundation(NSError)
}

extension DomainError where Reason == DiagnosticReason {
    package init(subject: String, _ error: any Error) {
        self =
            switch error {
                case is CancellationError: Self(subject: subject, reason: .cancelled)
                case let error as Self: error
                case let error as SubprocessError: Self(subject: subject, reason: .process(DomainError<ProcessReason>(subject: subject, reason: .subprocess(error))))
                case let error as DecodingError: Self(subject: subject, reason: .malformed(.preservingCodingContext(error)))
                case let error as DomainError<ProcessReason>: Self(subject: subject, reason: .process(error))
                case let error as DomainError<FileReason>: Self(subject: subject, reason: .file(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }
}
