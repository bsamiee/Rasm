package import CasePaths
package import Encoding
package import Files
package import Foundation
package import Processes
internal import Subprocess
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable @ErrorReason package enum DiagnosticReason: ClassifyingReason {
    case timedOut(Duration)
    case cancelled
    case malformed(NSError)
    case process(DomainError<ProcessReason>)
    case file(DomainError<FileReason>)
    case system(Errno)
    case foundation(NSError)

    package init(classifying error: any Error) {
        self = switch error {
        case is CancellationError: .cancelled
        case let value as DomainError<ProcessReason>: .process(value)
        case let value as DomainError<FileReason>: .file(value)
        case let value as Errno: .system(value)
        default: .foundation(error as NSError)
        }
    }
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
