package import CasePaths
package import CoreGraphics
package import Encoding
import Foundation
package import Processes
package import System

// --- [ERRORS] --------------------------------------------------------------------------

package struct HostFailure: ModuleError, Equatable {
    package struct GraphicsStatus: Equatable, Sendable, StatusCode {
        package let code: CGError

        package init(_ code: CGError) {
            self.code = code
        }

        package var name: String {
            switch code {
                case .success: "kCGErrorSuccess"
                case .failure: "kCGErrorFailure"
                case .illegalArgument: "kCGErrorIllegalArgument"
                case .invalidConnection: "kCGErrorInvalidConnection"
                case .invalidContext: "kCGErrorInvalidContext"
                case .cannotComplete: "kCGErrorCannotComplete"
                case .notImplemented: "kCGErrorNotImplemented"
                case .rangeCheck: "kCGErrorRangeCheck"
                case .typeCheck: "kCGErrorTypeCheck"
                case .invalidOperation: "kCGErrorInvalidOperation"
                case .noneAvailable: "kCGErrorNoneAvailable"
                @unknown default: String(code.rawValue)
            }
        }
    }

    @CasePathable
    package enum Reason: Equatable, Sendable {
        case absent
        case size(expected: Int, read: Int)
        case malformed(String)
        case system(Errno)
        case mach(ProcessFailure.Status)
        case graphics(GraphicsStatus)
        case notify(DarwinNotification.Failure)
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .system(let error as any Error), .notify(let error as any Error): [NSUnderlyingErrorKey: error]
            case .graphics(let status): [NSUnderlyingErrorKey: NSError(domain: NSOSStatusErrorDomain, code: Int(status.code.rawValue), userInfo: [NSLocalizedDescriptionKey: status.name])]
            case .absent, .size, .malformed, .mach: [:]
        }
    }
}
