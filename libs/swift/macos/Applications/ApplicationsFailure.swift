package import CasePaths
package import CodeSigning
package import Encoding
package import Files
package import Foundation
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct ApplicationsFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case absent
        case alreadyRunning
        case notRunning
        case outsideScope
        case refused
        case unmatched(SearchError)
        case codeSigning(CodeSigningFailure)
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
                case let error as Self: error
                case let error as CodeSigningFailure: Self(subject: subject, reason: .codeSigning(error))
                case let error as FileFailure: Self(subject: subject, reason: .file(error))
                case let error as Errno: Self(subject: subject, reason: .system(error))
                default: Self(subject: subject, reason: .foundation(error as NSError))
            }
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .unmatched(let error as any Error), .codeSigning(let error as any Error), .file(let error as any Error), .system(let error as any Error), .foundation(let error as any Error):
                [NSUnderlyingErrorKey: error]
            case .absent, .alreadyRunning, .notRunning, .outsideScope, .refused: [:]
        }
    }
}
