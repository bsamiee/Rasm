package import CasePaths
package import CodeSigning
package import Encoding
package import Foundation
package import ServiceManagement
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct LaunchdFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case noExecutable
        case requiresApproval(NSError?)
        case registrationStatus(SMAppService.Status, underlying: NSError?)
        case codeSigning(CodeSigningFailure)
        case system(Errno)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .codeSigning(let error as any Error), .system(let error as any Error), .foundation(let error as any Error):
                [NSUnderlyingErrorKey: error]
            case .requiresApproval(let underlying), .registrationStatus(_, let underlying):
                underlying.map { error in [NSUnderlyingErrorKey: error] } ?? [:]
            case .noExecutable: [:]
        }
    }
}
