package import CasePaths
package import Errors
package import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

package struct RPCError: ModuleError, Equatable {
    package enum Delivery: Equatable, Sendable {
        case notSent
        case mayHaveReachedPeer
    }

    @CasePathable
    @ErrorReason
    package enum Reason {
        case transport(NSError)
        case closed
        case atCapacity
        case decodingFailed(NSError)
        case malformed(NSError)
        case encodingFailed(NSError)
        case refused(JSONRPCError)
        case timedOut(Duration)
        case cancelled
    }

    package let subject: String
    package let reason: Reason
    package let delivery: Delivery?

    package init(subject: String, reason: Reason, delivery: Delivery? = nil) {
        (self.subject, self.reason, self.delivery) = (subject, reason, delivery)
    }
}

// --- [OPERATIONS] ----------------------------------------------------------------------

extension RPCError {
    init(
        subject: String,
        cause: any Error,
        classifiedBy reason: (NSError) -> Reason = Reason.transport,
        delivery: Delivery? = nil,
    ) {
        self.init(
            subject: subject,
            reason: cause is CancellationError ? .cancelled : reason(.preservingCodingContext(cause)),
            delivery: delivery,
        )
    }
}
