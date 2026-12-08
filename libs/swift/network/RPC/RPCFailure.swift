package import CasePaths
package import Encoding
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct RPCFailure: ModuleError, Equatable {
    package enum Delivery: Equatable, Sendable {
        case notSent
        case mayHaveReachedPeer
    }

    @CasePathable
    package enum Reason: Equatable, Sendable {
        case transport(NSError)
        case closed
        case atCapacity
        case decodingFailed(NSError)
        case malformed(NSError)
        case encodingFailed(NSError)
        case refused(RPCError)
        case timedOut(Duration)
        case cancelled
    }

    package let subject: String
    package let reason: Reason
    package let delivery: Delivery?

    package init(subject: String, reason: Reason, delivery: Delivery? = nil) {
        (self.subject, self.reason, self.delivery) = (subject, reason, delivery)
    }

    package var errorUserInfo: [String: Any] {
        switch reason {
            case .transport(let error), .decodingFailed(let error), .malformed(let error), .encodingFailed(let error):
                [NSUnderlyingErrorKey: error]
            case .refused(let error):
                [NSUnderlyingErrorKey: error]
            case .closed, .atCapacity, .timedOut, .cancelled: [:]
        }
    }
}

extension RPCFailure {
    init(subject: String, cause: any Error, classifiedBy reason: (NSError) -> Reason = Reason.transport, delivery: Delivery? = nil) {
        self.init(subject: subject, reason: cause is CancellationError ? .cancelled : reason(.preservingCodingContext(cause)), delivery: delivery)
    }
}
