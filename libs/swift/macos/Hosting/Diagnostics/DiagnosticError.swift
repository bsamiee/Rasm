package import CasePaths
package import Encoding
package import Files
package import Foundation
package import Processes
internal import Subprocess
package import System

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage package struct DiagnosticError: ClassifyingError {
    @CasePathable @ErrorReason package enum Reason {
        case timedOut(Duration)
        case cancelled
        case malformed(NSError)
        case process(ProcessError)
        case file(FileError)
        case system(Errno)
        case foundation(NSError)
    }

    package init(subject: String, classifying error: any Error) {
        self.subject = subject
        self.reason =
            switch error {
            case let error as SubprocessError: .process(.init(subject: subject, reason: .subprocess(error)))
            case let error as DecodingError: .malformed(.preservingCodingContext(error))
            case is CancellationError: .cancelled
            case let value as ProcessError: .process(value)
            case let value as FileError: .file(value)
            case let value as Errno: .system(value)
            default: .foundation(error as NSError)
            }
    }
}
