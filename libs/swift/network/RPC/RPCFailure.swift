package import CasePaths
package import Encoding
import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct RPCFailure: ModuleError {
    @CasePathable
    package enum Reason: Sendable {
        case transport(any Error)
        case closed
        case unreadable(DecodingError)
        case malformed(DecodingError)
        case unencodable(EncodingError)
        case refused(RPCError)
        case timedOut(Duration)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .transport(let error), .unreadable(let error as any Error), .malformed(let error as any Error), .unencodable(let error as any Error), .refused(let error as any Error):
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
                case let error as DecodingError: .unreadable(error)
                case let error as EncodingError: .unencodable(error)
                case is CancellationError: .cancelled
                default: .transport(cause)
            }
    }
}
