package import CasePaths
package import Encoding
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct RPCFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case transport(NSError)
        case closed
        case decodingFailed(NSError)
        case malformed(NSError)
        case encodingFailed(NSError)
        case refused(RPCError)
        case timedOut(Duration)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package init(subject: String, reason: Reason) {
        (self.subject, self.reason) = (subject, reason)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .transport(let error), .decodingFailed(let error), .malformed(let error), .encodingFailed(let error):
                [NSUnderlyingErrorKey: error]
            case .refused(let error):
                [NSUnderlyingErrorKey: error]
            case .closed, .timedOut, .cancelled: [:]
        }
    }
}

extension RPCFailure {
    init(subject: String, cause: any Error) {
        self.subject = subject
        reason =
            switch cause {
                case let error as DecodingError: .decodingFailed(error as NSError)
                case let error as EncodingError: .encodingFailed(error as NSError)
                case is CancellationError: .cancelled
                default: .transport(cause as NSError)
            }
    }
}
