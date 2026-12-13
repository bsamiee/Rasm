public import CasePaths
public import Encoding
public import Foundation

// --- [ERRORS] --------------------------------------------------------------------------

@ErrorStorage public struct RPCError: DomainError {
    @CasePathable @ErrorReason public enum Reason {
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
}

extension RPCError {
    init(subject: String, cause: any Error, classifiedBy reason: (NSError) -> RPCError.Reason = RPCError.Reason.transport) {
        self.init(subject: subject, reason: cause is CancellationError ? .cancelled : reason(.preservingCodingContext(cause)))
    }
}
