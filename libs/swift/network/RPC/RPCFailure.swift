package import CasePaths
package import Encoding
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct RPCFailure: ModuleError, Equatable {
    @CasePathable
    package enum Reason: Equatable, Sendable {
        case transport(NSError)
        case closed
        case unreadable(NSError)
        case malformed(NSError)
        case unencodable(NSError)
        case refused(RPCError)
        case timedOut(Duration)
        case cancelled
    }

    package let subject: String
    package let reason: Reason

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .transport(let error), .unreadable(let error), .malformed(let error), .unencodable(let error):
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
                case let error as DecodingError: .unreadable(error as NSError)
                case let error as EncodingError: .unencodable(error as NSError)
                case is CancellationError: .cancelled
                default: .transport(cause as NSError)
            }
    }
}
