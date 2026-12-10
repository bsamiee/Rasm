public import CasePaths
public import Errors
public import Foundation

// --- [TYPES] ---------------------------------------------------------------------------

public typealias RPCError = DomainError<RPCReason>

// --- [ERRORS] --------------------------------------------------------------------------

@CasePathable
@ErrorReason
public enum RPCReason {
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

extension RPCError {
    init(
        subject: String,
        cause: any Error,
        classifiedBy reason: (NSError) -> RPCReason = RPCReason.transport,
    ) {
        self.init(
            subject: subject,
            reason: cause is CancellationError ? .cancelled : reason(.preservingCodingContext(cause)),
        )
    }
}
