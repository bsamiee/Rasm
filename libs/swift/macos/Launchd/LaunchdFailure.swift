package import CasePaths
package import CodeSigning
package import Encoding
package import Foundation
import SPI.Launchd
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct LaunchdFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case noExecutable
        case undeclared
        case ambiguous([String])
        case alreadyHandled
        case requiresApproval
        case pipeUnavailable
        case xpc(code: Int32, description: String)
        case codeSigning(CodeSigningFailure)
        case system(Errno)
        case foundation(NSError)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package init(subject: String, xpcError code: Int32) {
        let message = unsafe String(cString: xpc_strerror(code))
        self.init(subject: subject, reason: .xpc(code: code, description: message))
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .codeSigning(let error as any Error), .system(let error as any Error), .foundation(let error as any Error):
                [NSUnderlyingErrorKey: error]
            case .xpc(let code, let description):
                [NSUnderlyingErrorKey: NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSLocalizedDescriptionKey: description])]
            case .noExecutable, .undeclared, .ambiguous, .alreadyHandled, .requiresApproval, .pipeUnavailable: [:]
        }
    }
}
