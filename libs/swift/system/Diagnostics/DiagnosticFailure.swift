package import CasePaths
package import CodeSigning
package import Encoding
package import Files
package import Foundation
package import Processes
package import Subprocess
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct DiagnosticFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case timedOut(Duration)
        case cancelled
        case malformed(NSError)
        case exit(TerminationStatus, standardError: String)
        case subprocess(SubprocessError)
        case codeSigning(CodeSigningFailure)
        case process(ProcessFailure)
        case file(FileFailure)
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
                case let error as SubprocessError: Self(subject: subject, reason: .subprocess(error))
                case let error as DecodingError: Self(subject: subject, reason: .malformed(error as NSError))
                case let error as CodeSigningFailure: Self(subject: subject, reason: .codeSigning(error))
                case let error as ProcessFailure: Self(subject: subject, reason: .process(error))
                case let error as FileFailure: Self(subject: subject, reason: .file(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .malformed(let error as any Error), .subprocess(let error as any Error), .codeSigning(let error as any Error), .process(let error as any Error),
                .file(let error as any Error), .system(let error as any Error), .foundation(let error as any Error):
                [NSUnderlyingErrorKey: error]
            case .timedOut, .cancelled, .exit: [:]
        }
    }
}
